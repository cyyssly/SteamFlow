import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:image/image.dart' as img;
import 'package:steam_flow/models/video_item.dart';
import 'package:steam_flow/services/lan_protocol.dart';
import 'package:steam_flow/services/media_store_service.dart';
import 'package:steam_flow/services/video_formats.dart';
import 'package:steam_flow/services/video_thumbnail_service.dart';
import 'package:steam_flow/utils/filename_compare.dart';

/// 缩略图转码任务（可在后台 isolate 执行）
class _ThumbTask {
  final Uint8List bytes;
  final int width;

  const _ThumbTask(this.bytes, this.width);
}

/// 顶层函数才能作为 [compute] 的入口
Uint8List? _encodeThumbnail(_ThumbTask task) {
  try {
    final decoded = img.decodeImage(task.bytes);
    if (decoded == null) return null;
    final resized = decoded.width <= task.width
        ? decoded
        : img.copyResize(
            decoded,
            width: task.width,
            interpolation: img.Interpolation.average,
          );
    return Uint8List.fromList(img.encodeJpg(resized, quality: 82));
  } catch (_) {
    return null;
  }
}

class _FolderCache {
  final List<VideoItem> videos;
  final DateTime timestamp;

  const _FolderCache(this.videos, this.timestamp);
}

/// 排序后的视频列表缓存（按排序参数区分）
///
/// 按时间/大小排序需要全量元数据；同一排序参数下的连续分页请求直接复用结果。
class _SortedCache {
  final List<VideoItem> videos;
  final DateTime timestamp;

  const _SortedCache(this.videos, this.timestamp);
}

/// 对外展示的一个共享文件夹条目。
///
/// 手机端同名（含仅大小写不同）的相册会合并成一条，[paths] 保留各自
/// 的真实路径，列表接口通过文件名生成条目 id，原片/缩略图再据此
/// 还原到具体路径，避免合并后无法读取。
class _SharedFolder {
  final String id;
  final String name;
  final List<String> paths;

  const _SharedFolder(this.id, this.name, this.paths);
}

/// 局域网 HTTP 视频服务（只读）。
///
/// 提供设备信息、共享目录列表、分页视频元数据、首帧缩略图与原片。
/// 原片接口完整支持 `Range` / `HEAD`，供播放器起播与拖动进度条。
class LanServerService {
  static final LanServerService instance = LanServerService._();

  LanServerService._();

  /// 目录扫描结果缓存时长。
  static const Duration _scanCacheDuration = Duration(seconds: 60);

  /// 排序结果缓存上限，避免反复切换排序导致缓存无限增长
  static const int _maxSortCacheEntries = 24;

  HttpServer? _server;
  int _port = LanProtocol.defaultHttpPort;
  String _deviceId = '';
  String _deviceName = 'SteamFlow';
  List<String> Function()? _folderPaths;
  bool Function()? _recursiveScan;
  List<String> Function()? _excludedPaths;
  bool Function()? _remoteExcludeEnabled;
  bool Function()? _remoteCopyEnabled;
  void Function(String path)? _onExcludedPath;

  final Map<String, _FolderCache> _folderCache = {};

  /// 排序结果缓存，键为「目录|排序方式|方向|随机种子」
  final Map<String, _SortedCache> _sortCache = {};

  /// 已取过帧的视频信息缓存，避免分页时重复解码同一批文件
  final Map<String, VideoFrameInfo?> _frameCache = {};

  /// 条目内的「视频标识 → 绝对路径」映射（按条目签名缓存），
  /// 合并多个同名相册后仍能还原到各自的真实路径
  final Map<String, Map<String, String>> _idPathCache = {};

  bool get isRunning => _server != null;

  int get port => _server?.port ?? _port;

  /// 启动（或更新配置）服务。
  ///
  /// [excludedPaths] 返回本机已被排除播放的视频，这类文件不会对外列出。
  Future<void> start({
    required String deviceId,
    required String deviceName,
    required List<String> Function() folderPaths,
    required bool Function() recursiveScan,
    required List<String> Function() excludedPaths,
    bool Function()? remoteExcludeEnabled,
    bool Function()? remoteCopyEnabled,
    void Function(String path)? onExcludedPath,
  }) async {
    _deviceId = deviceId;
    _deviceName = deviceName;
    _folderPaths = folderPaths;
    _recursiveScan = recursiveScan;
    _excludedPaths = excludedPaths;
    _remoteExcludeEnabled = remoteExcludeEnabled;
    _remoteCopyEnabled = remoteCopyEnabled;
    _onExcludedPath = onExcludedPath;

    if (_server != null) return;

    HttpServer? server;
    var candidate = LanProtocol.defaultHttpPort;
    for (var i = 0; i < 8 && server == null; i++) {
      try {
        server = await HttpServer.bind(InternetAddress.anyIPv4, candidate);
      } on SocketException {
        candidate++;
      }
    }
    if (server == null) {
      throw const SocketException('LAN server port unavailable');
    }

    _server = server;
    _port = server.port;
    server.listen(_handleRequest, onError: (_) {});
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _folderCache.clear();
    _sortCache.clear();
    _frameCache.clear();
    _idPathCache.clear();
    await server?.close(force: true);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    try {
      final uri = request.uri;
      switch (uri.path) {
        case LanProtocol.infoPath:
          await _writeJson(response, _info());
          return;
        case LanProtocol.foldersPath:
          await _writeJson(response, {'folders': await _foldersJson()});
          return;
        case LanProtocol.videosPath:
          await _serveVideos(uri, response);
          return;
        case LanProtocol.videoPath:
          await _serveVideo(request, uri, response);
          return;
        case LanProtocol.thumbPath:
          await _serveThumb(uri, response);
          return;
        case LanProtocol.excludePath:
          await _serveExclude(request, uri, response);
          return;
        default:
          response.statusCode = HttpStatus.notFound;
          response.write('Not Found');
          await response.close();
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.internalServerError;
        response.write('Server Error');
        await response.close();
      } catch (_) {
        // 连接已被对端关闭，忽略
      }
    }
  }

  Map<String, Object?> _info() {
    return {
      'v': LanProtocol.version,
      'id': _deviceId,
      'name': _deviceName,
      'port': _port,
      // 与共享列表保持一致：手机端同名相册已合并为一条
      'folders': _sharedFolders().length,
      'platform': Platform.operatingSystem,
      // 允许远端执行的操作，客户端据此决定按钮是否可用
      'rx': _remoteExcludeEnabled?.call() ?? false,
      'rc': _remoteCopyEnabled?.call() ?? false,
    };
  }

  /// 把本机共享文件夹整理成对外条目。
  ///
  /// 手机端同名（含仅大小写不同）的相册合并为一条；桌面端一个路径一条。
  List<_SharedFolder> _sharedFolders() {
    final paths = _folderPaths?.call() ?? const <String>[];
    if (paths.isEmpty) return const [];
    if (!Platform.isAndroid) {
      return [
        for (final path in paths)
          _SharedFolder(folderIdFor(path), _folderName(path), [path]),
      ];
    }
    final byName = <String, List<String>>{};
    for (final path in paths) {
      byName.putIfAbsent(_folderName(path).toLowerCase(), () => []).add(path);
    }
    return [
      for (final entry in byName.entries)
        // 展示名与 id 沿用组内第一个路径，保证已保存的共享选择仍能命中
        _SharedFolder(
          folderIdFor(entry.value.first),
          _folderName(entry.value.first),
          entry.value,
        ),
    ];
  }

  Future<List<Map<String, Object?>>> _foldersJson() async {
    final result = <Map<String, Object?>>[];
    for (final folder in _sharedFolders()) {
      final videos = await _videosForFolder(folder);
      result.add({
        'id': folder.id,
        'name': folder.name,
        'count': videos.length,
      });
    }
    return result;
  }

  /// 条目内所有目录的视频；合并了多个同名相册时按完整路径去重
  Future<List<VideoItem>> _videosForFolder(_SharedFolder folder) async {
    if (folder.paths.length == 1) return _videosForPath(folder.paths.first);
    final seen = <String>{};
    final result = <VideoItem>[];
    for (final path in folder.paths) {
      for (final item in await _videosForPath(path)) {
        if (seen.add(item.path)) result.add(item);
      }
    }
    return result;
  }

  Future<List<VideoItem>> _videosForPath(String folder) async {
    final cached = _folderCache[folder];
    if (cached != null &&
        DateTime.now().difference(cached.timestamp) < _scanCacheDuration) {
      return cached.videos;
    }
    final videos = await _scanFolder(folder);
    // 目录内容变化后，旧的排序与标识结果不再有效
    _sortCache.removeWhere((key, _) => key.startsWith('$folder|'));
    _idPathCache.clear();
    _folderCache[folder] = _FolderCache(videos, DateTime.now());
    return videos;
  }

  /// 条目内「视频标识 -> 绝对路径」映射，按最近一次扫描结果生成。
  ///
  /// 合并条目的标识带目录序号（`i:相对路径`），序号直接来自视频所属的
  /// 共享目录，不依赖路径前缀比较，因此 MediaStore 返回的路径写法与
  /// 相册路径不一致时也能还原回同一个文件。
  Future<Map<String, String>> _idsForFolder(_SharedFolder folder) async {
    final signature = _folderSignature(folder);
    final cached = _idPathCache[signature];
    if (cached != null) return cached;

    final result = <String, String>{};
    for (var i = 0; i < folder.paths.length; i++) {
      final root = folder.paths[i];
      for (final item in await _videosForPath(root)) {
        final relative = _relativeTo(root, item.path);
        if (relative.isEmpty) continue;
        result[folder.paths.length == 1 ? relative : '$i:$relative'] =
            item.path;
      }
    }
    _idPathCache[signature] = result;
    return result;
  }

  /// 条目签名：标识分配相关因素（标识与包含的目录）变化时重建映射
  static String _folderSignature(_SharedFolder folder) =>
      '${folder.id}|${folder.paths.join('|')}';

  /// 根据条目 id 与视频 id 还原到绝对路径
  Future<String?> _resolveVideo(_SharedFolder folder, String? id) async {
    if (id == null || id.isEmpty) return null;

    // 快路径：标识本身就能还原成路径（单个目录为相对路径，合并条目为
    // `序号:相对路径`）。播放期间的每个 Range 请求都会调用这里，而映射
    // 缓存 60 秒就会过期；若每次都触发整目录扫描（手机端还要查询
    // MediaStore），服务端会短暂停止发送数据，播放器随即耗尽缓存，
    // 表现为周期性缓冲停顿。
    //
    // 这里不做 existsSync 校验：高码率播放时 Range 请求非常密集，
    // 每请求一次同步 stat 会拖慢主 isolate 的事件循环。标识按结构
    // 拼接出的路径本身就是准确的，文件不存在时由各调用方兜底
    // （_serveVideo 的 stat 回 404、_serveThumb 的取帧失败、
    // _serveExclude 的扫描列表匹配）。
    final direct = _directPathFor(folder, id);
    if (direct != null) return direct;

    final known = (await _idsForFolder(folder))[id];
    if (known != null) return known;

    // 兼容不带序号的旧标识：优先选择文件确实存在的目录
    String? fallback;
    for (final root in folder.paths) {
      final resolved = _resolveWithin(root, id);
      if (resolved == null) continue;
      if (File(resolved).existsSync()) return resolved;
      fallback ??= resolved;
    }
    return fallback;
  }

  /// 把标识直接拼成绝对路径（不做目录扫描，也不校验是否存在）。
  ///
  /// 单个目录的标识就是相对路径；合并条目的标识是 `序号:相对路径`。
  static String? _directPathFor(_SharedFolder folder, String id) {
    if (folder.paths.length == 1) {
      return _resolveWithin(folder.paths.first, id);
    }
    final separator = id.indexOf(':');
    if (separator <= 0) return null;
    final index = int.tryParse(id.substring(0, separator));
    if (index == null || index < 0 || index >= folder.paths.length) {
      return null;
    }
    return _resolveWithin(folder.paths[index], id.substring(separator + 1));
  }

  Future<List<VideoItem>> _scanFolder(String folder) async {
    // Android 走 MediaStore：绕过 Scoped Storage，并复用其已索引的宽高与大小
    if (Platform.isAndroid) {
      final items = await MediaStoreService.getFolderVideos(folder);
      return items
          .where(
            (item) =>
                isSupportedVideoPath(item.path) && !_isExcluded(item.path),
          )
          .toList()
        ..sort((a, b) => compareFileNames(a.name, b.name));
    }

    final dir = Directory(folder);
    if (!await dir.exists()) return const [];

    final recursive = _recursiveScan?.call() ?? true;
    final files = <File>[];
    await for (final entity in dir.list(
      recursive: recursive,
      followLinks: false,
    )) {
      if (entity is File &&
          isSupportedVideoPath(entity.path) &&
          !_isExcluded(entity.path)) {
        files.add(entity);
      }
    }
    files.sort((a, b) => a.path.compareTo(b.path));

    final items = <VideoItem>[];
    for (final file in files) {
      DateTime? modifiedTime;
      int? sizeBytes;
      try {
        final stat = await file.stat();
        modifiedTime = stat.modified;
        sizeBytes = stat.size;
      } catch (_) {
        // 文件被占用/权限不足时忽略，对应信息显示为「未知」
      }
      items.add(
        VideoItem(
          name: file.path.split(Platform.pathSeparator).last,
          path: file.path,
          modifiedTime: modifiedTime,
          sizeBytes: sizeBytes,
        ),
      );
    }
    return items;
  }

  /// 按查询参数返回排好序的视频列表。
  ///
  /// 支持 `sort=name|time|size|random` 与 `order=asc|desc`；
  /// 不传 `sort` 时保持目录扫描的默认顺序。
  /// 随机排序用 `seed` 保证同一次浏览的各页顺序一致。
  Future<_SortedCache> _videosForServe(
    _SharedFolder folder, {
    String? sort,
    required String order,
    required String seed,
  }) async {
    final videos = await _videosForFolder(folder);
    if (sort == null || sort.isEmpty) {
      return _SortedCache(videos, DateTime.now());
    }

    // 单目录条目沿用目录路径作缓存键，合并条目用条目标识
    final key =
        '${folder.paths.length == 1 ? folder.paths.first : folder.id}'
        '|$sort|$order|$seed';
    final cached = _sortCache[key];
    if (cached != null) {
      if (DateTime.now().difference(cached.timestamp) < _scanCacheDuration) {
        return cached;
      }
      _sortCache.remove(key);
    }

    final descending = order == 'desc';
    List<VideoItem> sorted;

    switch (sort) {
      case 'random':
        sorted = [...videos]
          ..sort(
            (a, b) =>
                _hash('$seed:${a.path}').compareTo(_hash('$seed:${b.path}')),
          );
        break;
      case 'name':
        sorted = [
          ...videos,
        ]..sort((a, b) => compareFileNames(a.name, b.name));
        if (descending) sorted = sorted.reversed.toList();
        break;
      case 'size':
        sorted = [...videos]
          ..sort((a, b) => (a.sizeBytes ?? 0).compareTo(b.sizeBytes ?? 0));
        if (descending) sorted = sorted.reversed.toList();
        break;
      case 'time':
        sorted = [...videos]
          ..sort(
            (a, b) => (a.modifiedTime?.millisecondsSinceEpoch ?? 0).compareTo(
              b.modifiedTime?.millisecondsSinceEpoch ?? 0,
            ),
          );
        if (descending) sorted = sorted.reversed.toList();
        break;
      default:
        sorted = videos;
    }

    final result = _SortedCache(sorted, DateTime.now());
    if (_sortCache.length > _maxSortCacheEntries) {
      _sortCache.remove(_sortCache.keys.first);
    }
    _sortCache[key] = result;
    return result;
  }

  Future<void> _serveVideos(Uri uri, HttpResponse response) async {
    final root = _folderById(uri.queryParameters['folder']);
    if (root == null) {
      response.statusCode = HttpStatus.notFound;
      response.write('Folder Not Found');
      await response.close();
      return;
    }

    final offset = (int.tryParse(uri.queryParameters['offset'] ?? '') ?? 0)
        .clamp(0, 1 << 30);
    final limit = (int.tryParse(uri.queryParameters['limit'] ?? '') ?? 60)
        .clamp(1, 500);

    final serve = await _videosForServe(
      root,
      sort: uri.queryParameters['sort'],
      order: uri.queryParameters['order'] == 'desc' ? 'desc' : 'asc',
      seed: uri.queryParameters['seed'] ?? '',
    );
    final videos = serve.videos;
    final page = videos.skip(offset).take(limit).toList();
    final frameInfos = await _frameInfosForPage(page);

    final ids = await _idsForFolder(root);
    final idByPath = <String, String>{};
    for (final entry in ids.entries) {
      idByPath[entry.value] = entry.key;
    }

    final itemsJson = <Map<String, Object?>>[];
    for (var i = 0; i < page.length; i++) {
      final item = page[i];
      final info = frameInfos[i];
      itemsJson.add({
        'id': idByPath[item.path] ?? _relativeTo(root.paths.first, item.path),
        'name': item.name,
        'size': item.sizeBytes,
        'mtime': item.modifiedTime?.millisecondsSinceEpoch,
        'width': info?.width ?? item.width,
        'height': info?.height ?? item.height,
        'aspect': info?.aspectRatio ?? item.aspectRatio,
      });
    }

    await _writeJson(response, {
      'total': videos.length,
      'offset': offset,
      'items': itemsJson,
    });
  }

  /// 为当前页补齐帧信息（宽高比/真实分辨率）。
  ///
  /// 桌面端扫描不到尺寸，必须解码一帧；取帧结果同时写入
  /// [VideoThumbnailService] 的缓存，随后请求同一视频的缩略图可直接命中。
  Future<List<VideoFrameInfo?>> _frameInfosForPage(List<VideoItem> page) async {
    final result = List<VideoFrameInfo?>.filled(page.length, null);
    final pendingPaths = <String>[];
    final pendingIndexes = <int>[];

    for (var i = 0; i < page.length; i++) {
      final item = page[i];
      if (item.width != null && item.height != null && item.height! > 0) {
        result[i] = VideoFrameInfo(
          aspectRatio: item.width! / item.height!,
          width: item.width,
          height: item.height,
        );
        _frameCache[item.path] = result[i];
      } else if (item.aspectRatio != null) {
        result[i] = VideoFrameInfo(aspectRatio: item.aspectRatio);
        _frameCache[item.path] = result[i];
      } else if (_frameCache.containsKey(item.path)) {
        result[i] = _frameCache[item.path];
      } else {
        pendingPaths.add(item.path);
        pendingIndexes.add(i);
      }
    }

    if (pendingPaths.isNotEmpty) {
      final infos = await VideoThumbnailService.readSizes(pendingPaths);
      for (var i = 0; i < pendingPaths.length; i++) {
        result[pendingIndexes[i]] = infos[i];
        _frameCache[pendingPaths[i]] = infos[i];
      }
    }
    return result;
  }

  /// 原片接口：支持 `Range` 与 `HEAD`。
  ///
  /// 播放器起播与拖动进度条都会发送 `Range: bytes=...`，
  /// 必须返回 206 + `Content-Range`，否则表现为无法跳转或反复重连。
  Future<void> _serveVideo(
    HttpRequest request,
    Uri uri,
    HttpResponse response,
  ) async {
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      await response.close();
      return;
    }

    final root = _folderById(uri.queryParameters['folder']);
    if (root == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final fullPath = await _resolveVideo(root, uri.queryParameters['id']);
    if (fullPath == null) {
      response.statusCode = HttpStatus.forbidden;
      await response.close();
      return;
    }

    final file = File(fullPath);
    FileStat stat;
    try {
      stat = await file.stat();
    } catch (_) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    if (stat.type == FileSystemEntityType.notFound) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }

    final size = stat.size;
    final etag = '"${stat.modified.millisecondsSinceEpoch}-$size"';
    response.headers.contentType = _contentType(fullPath);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.etagHeader, etag);
    response.headers.set(
      HttpHeaders.cacheControlHeader,
      'public, max-age=3600',
    );

    if (request.headers.value(HttpHeaders.ifNoneMatchHeader) == etag) {
      response.statusCode = HttpStatus.notModified;
      await response.close();
      return;
    }

    final isHead = request.method == 'HEAD';
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);

    // If-Range 不匹配：客户端的续传分片来自旧版本文件，忽略 Range 返回完整内容
    final ifRange = request.headers.value(HttpHeaders.ifRangeHeader);
    if (rangeHeader != null &&
        rangeHeader.isNotEmpty &&
        ifRange != null &&
        ifRange != etag) {
      response.contentLength = size;
      if (!isHead) await _sendFileInChunks(response, file, 0, size);
      await response.close();
      return;
    }

    if (rangeHeader == null || rangeHeader.isEmpty) {
      response.contentLength = size;
      if (!isHead) await _sendFileInChunks(response, file, 0, size);
      await response.close();
      return;
    }

    final range = _parseRange(rangeHeader, size);
    if (range == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$size');
      response.contentLength = 0;
      await response.close();
      return;
    }

    response.statusCode = HttpStatus.partialContent;
    response.headers.set(
      HttpHeaders.contentRangeHeader,
      'bytes ${range.start}-${range.end}/$size',
    );
    response.contentLength = range.end - range.start + 1;
    if (!isHead) {
      await _sendFileInChunks(response, file, range.start, range.end + 1);
    }
    await response.close();
  }

  /// 按 [chunkSize] 大块读取文件并写入响应（区间 [start, end)）。
  ///
  /// 不用 [File.openRead] 的默认流：它按 64KB 小块逐块写入，高码率
  /// 视频播放时 Range 请求密集，每次小块写入都要过一遍事件循环调度，
  /// 事件循环一忙（列表滚动、缩略图解码回调都跑在同一个 isolate 上）
  /// 发送就会被推迟，mpv 端表现为供数断续、音画失步。大块读取
  /// 把写 socket 次数降低一个数量级，显著缓解该问题。
  static const int _chunkSize = 1024 * 1024;

  Future<void> _sendFileInChunks(
    HttpResponse response,
    File file,
    int start,
    int end,
  ) async {
    final raf = await file.open(mode: FileMode.read);
    try {
      await raf.setPosition(start);
      var remaining = end - start;
      while (remaining > 0) {
        final toRead = remaining < _chunkSize ? remaining : _chunkSize;
        final data = await raf.read(toRead);
        if (data.isEmpty) break;
        response.add(data);
        // 让出事件循环，避免长文件独占主 isolate 卡住 UI 与其他请求
        if (remaining > _chunkSize) {
          await Future<void>.value();
        }
        remaining -= data.length;
      }
      await response.flush();
    } finally {
      await raf.close();
    }
  }

  /// 解析单段 `Range` 请求头，非法时返回 null（调用方回 416）。
  ///
  /// 支持 `bytes=start-end`、`bytes=start-`、`bytes=-suffix` 三种形式；
  /// 多段范围只取第一段（mpv/浏览器不会依赖多段响应）。
  static ({int start, int end})? _parseRange(String header, int size) {
    if (size <= 0) return null;
    if (!header.startsWith('bytes=')) return null;
    final spec = header.substring('bytes='.length).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash == -1) return null;

    final startText = spec.substring(0, dash).trim();
    final endText = spec.substring(dash + 1).trim();

    int start;
    int end;
    if (startText.isEmpty) {
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      start = size - suffix;
      if (start < 0) start = 0;
      end = size - 1;
    } else {
      final parsedStart = int.tryParse(startText);
      if (parsedStart == null || parsedStart < 0 || parsedStart >= size) {
        return null;
      }
      start = parsedStart;
      if (endText.isEmpty) {
        end = size - 1;
      } else {
        final parsedEnd = int.tryParse(endText);
        if (parsedEnd == null || parsedEnd < start) return null;
        end = parsedEnd >= size ? size - 1 : parsedEnd;
      }
    }
    return (start: start, end: end);
  }

  /// 缩略图接口：取首帧并转码为指定宽度的 JPEG。
  ///
  /// 取帧复用 [VideoThumbnailService]（各平台原生取帧，失败返回 null），
  /// 转码结果按「路径+修改时间+宽度」落盘缓存。
  Future<void> _serveThumb(Uri uri, HttpResponse response) async {
    final root = _folderById(uri.queryParameters['folder']);
    if (root == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    final fullPath = await _resolveVideo(root, uri.queryParameters['id']);
    if (fullPath == null) {
      response.statusCode = HttpStatus.forbidden;
      await response.close();
      return;
    }
    final width = (int.tryParse(uri.queryParameters['w'] ?? '') ?? 400).clamp(
      64,
      1024,
    );

    var mtime = 0;
    try {
      final stat = await File(fullPath).stat();
      if (stat.type != FileSystemEntityType.notFound) {
        mtime = stat.modified.millisecondsSinceEpoch;
      }
    } catch (_) {
      // 元数据不可用不影响取帧，缓存键退化为 0
    }

    final cacheFile = File(
      '${_thumbDir().path}${Platform.pathSeparator}'
      '${_hash('$fullPath|$mtime|$width')}.jpg',
    );
    Uint8List? thumb;
    if (await cacheFile.exists()) {
      try {
        thumb = await cacheFile.readAsBytes();
      } catch (_) {
        thumb = null;
      }
    }

    if (thumb == null || thumb.isEmpty) {
      final frame = await VideoThumbnailService.thumbnailFor(fullPath);
      if (frame == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      thumb = await compute(_encodeThumbnail, _ThumbTask(frame.bytes, width));
      if (thumb == null) {
        response.statusCode = HttpStatus.unsupportedMediaType;
        await response.close();
        return;
      }
      try {
        await cacheFile.writeAsBytes(thumb, flush: false);
      } catch (_) {
        // 缓存写入失败不影响本次响应
      }
    }

    response.headers.contentType = ContentType('image', 'jpeg');
    response.headers.set(
      HttpHeaders.cacheControlHeader,
      'public, max-age=86400',
    );
    response.contentLength = thumb.length;
    response.add(thumb);
    await response.close();
  }

  /// 远程排除播放：仅把文件记入本机排除列表，不删除磁盘文件。
  ///
  /// 请求方式必须是 POST；未开启「允许远程排除播放」时拒绝，
  /// 且只能排除当前共享目录中真实列出的视频（id 经过目录内校验）。
  Future<void> _serveExclude(
    HttpRequest request,
    Uri uri,
    HttpResponse response,
  ) async {
    if (request.method != 'POST') {
      response.statusCode = HttpStatus.methodNotAllowed;
      await response.close();
      return;
    }
    if (!(_remoteExcludeEnabled?.call() ?? false)) {
      response.statusCode = HttpStatus.forbidden;
      response.write('Remote Exclude Disabled');
      await response.close();
      return;
    }

    final folder = _folderById(uri.queryParameters['folder']);
    final fullPath = folder == null
        ? null
        : await _resolveVideo(folder, uri.queryParameters['id']);
    if (folder == null || fullPath == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }

    // 已排除过则直接成功，保证请求重试是幂等的
    if (_isExcluded(fullPath)) {
      await _writeJson(response, {'ok': true});
      return;
    }

    // 只允许排除该共享条目中确实存在的视频
    final videos = await _videosForFolder(folder);
    final normalized = fullPath.replaceAll('\\', '/');
    final exists = videos.any(
      (item) => item.path.replaceAll('\\', '/') == normalized,
    );
    if (!exists) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }

    // 本机其他逻辑按原始路径比较，Windows 下需还原为反斜杠分隔
    final storedPath = Platform.isWindows
        ? fullPath.replaceAll('/', '\\')
        : fullPath;
    _onExcludedPath?.call(storedPath);
    // 排除后目录与排序缓存失效，后续列表立即反映结果
    for (final path in folder.paths) {
      _folderCache.remove(path);
      _sortCache.removeWhere((key, _) => key.startsWith('$path|'));
    }
    _sortCache.removeWhere((key, _) => key.startsWith('${folder.id}|'));
    _idPathCache.clear();
    await _writeJson(response, {'ok': true});
  }

  Future<void> _writeJson(HttpResponse response, Object data) async {
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(data));
    await response.close();
  }

  /// 根据标识查找共享条目。
  ///
  /// 兼容升级前的旧标识：远端保存的引用可能指向组内非首个同名路径。
  _SharedFolder? _folderById(String? id) {
    if (id == null || id.isEmpty) return null;
    final folders = _sharedFolders();
    for (final folder in folders) {
      if (folder.id == id) return folder;
    }
    for (final folder in folders) {
      for (final path in folder.paths) {
        if (folderIdFor(path) == id) return folder;
      }
    }
    return null;
  }

  /// 为共享目录生成稳定标识。
  ///
  /// 不能直接使用列表下标：用户增删共享文件夹后位置会变化，
  /// 已持久化在其他设备上的选择会因此指向错误目录。
  static String folderIdFor(String path) {
    final normalized = path.replaceAll('\\', '/');
    return '${_hash('folder:$normalized')}${_hash('folder2:$normalized')}';
  }

  /// 判断某个绝对路径是否已被本机排除播放
  bool _isExcluded(String path) {
    final list = _excludedPaths?.call();
    if (list == null || list.isEmpty) return false;
    final normalized = path.replaceAll('\\', '/');
    for (final item in list) {
      if (item.replaceAll('\\', '/') == normalized) return true;
    }
    return false;
  }

  static String _folderName(String path) {
    final normalized = path.replaceAll('\\', '/');
    final segments = normalized.split('/').where((e) => e.isNotEmpty).toList();
    return segments.isEmpty ? path : segments.last;
  }

  /// 把远端传入的相对路径解析到共享目录内，越界时返回 null
  static String? _resolveWithin(String root, String relative) {
    if (relative.isEmpty) return null;
    final normalizedRoot = root.replaceAll('\\', '/');
    final stack = <String>[];
    for (final part in relative.replaceAll('\\', '/').split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (stack.isEmpty) return null;
        stack.removeLast();
      } else {
        stack.add(part);
      }
    }
    if (stack.isEmpty) return null;
    final joined = '$normalizedRoot/${stack.join('/')}';
    if (!joined.startsWith('$normalizedRoot/')) return null;
    // 统一还原为当前平台的分隔符：Windows 下 Shell 缩略图接口
    // （SHCreateItemFromParsingName）不接受正斜杠路径，而目录扫描与
    // 已排除列表保存的都是反斜杠路径，换回来还能保证缩略图缓存命中。
    return joined.replaceAll('/', Platform.pathSeparator);
  }

  /// 计算文件相对共享目录的路径，统一使用 '/' 分隔
  static String _relativeTo(String root, String path) {
    final normalizedRoot = root.replaceAll('\\', '/');
    final normalizedPath = path.replaceAll('\\', '/');
    if (normalizedPath == normalizedRoot) return '';
    if (normalizedPath.startsWith('$normalizedRoot/')) {
      return normalizedPath.substring(normalizedRoot.length + 1);
    }
    return normalizedPath.split('/').last;
  }

  static ContentType _contentType(String path) {
    final dot = path.lastIndexOf('.');
    final ext = dot == -1 ? '' : path.substring(dot + 1).toLowerCase();
    switch (ext) {
      case 'mp4':
      case 'm4v':
        return ContentType('video', 'mp4');
      case 'mov':
        return ContentType('video', 'quicktime');
      case 'mkv':
        return ContentType('video', 'x-matroska');
      case 'webm':
        return ContentType('video', 'webm');
      case 'avi':
        return ContentType('video', 'x-msvideo');
      case 'wmv':
        return ContentType('video', 'x-ms-wmv');
      default:
        return ContentType('application', 'octet-stream');
    }
  }

  Directory _thumbDir() {
    final dir = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}steam_flow_lan_thumbs',
    );
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    return dir;
  }

  /// FNV-1a 哈希，用于生成稳定的缩略图缓存文件名与目录标识
  static String _hash(String input) {
    var hash = 0x811c9dc5;
    for (final code in input.codeUnits) {
      hash ^= code;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }
}
