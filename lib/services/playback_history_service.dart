import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 最近播放记录（最多 [PlaybackHistoryService.maxRecords] 条）。
class PlaybackHistoryItem {
  final String key;
  final String name;
  const PlaybackHistoryItem({required this.key, required this.name});
}

/// 播放历史记录（最近播放的 10 条）。
///
/// 每条记录保存视频唯一键与显示名称，内存即时更新，落盘做 3 秒合并写入。
/// 由设置开关「记录播放历史」控制是否记录，关闭后不再写入和展示。
class PlaybackHistoryService {
  PlaybackHistoryService._();

  static final PlaybackHistoryService instance = PlaybackHistoryService._();

  static const String _prefsKey = 'playbackHistory';

  /// 保留的最近记录数
  static const int maxRecords = 10;

  final List<PlaybackHistoryItem> _entries = [];
  Timer? _flushTimer;

  /// 启动时加载一次，之后查询走内存
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = json.decode(raw);
      if (decoded is List) {
        _entries.clear();
        for (final item in decoded) {
          if (item is Map && item['key'] is String && item['name'] is String) {
            _entries.add(
              PlaybackHistoryItem(
                key: item['key'] as String,
                name: item['name'] as String,
              ),
            );
          }
        }
        if (_entries.length > maxRecords) {
          _entries.removeRange(maxRecords, _entries.length);
        }
      }
    } catch (_) {
      // 存储损坏时按无记录处理
    }
  }

  List<PlaybackHistoryItem> get records => List.unmodifiable(_entries);

  /// 记录一次播放：同键视频从历史中移除后重新插到最前，
  /// 并裁剪至最近 [maxRecords] 条。
  void record(String key, String name) {
    _entries.removeWhere((e) => e.key == key);
    _entries.insert(0, PlaybackHistoryItem(key: key, name: name));
    if (_entries.length > maxRecords) {
      _entries.removeRange(maxRecords, _entries.length);
    }
    _scheduleFlush();
  }

  /// 立即把内存中的记录写入磁盘（退出播放页时调用）
  void flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    unawaited(_write());
  }

  /// 清空记录（开关关闭时调用）
  void clear() {
    if (_entries.isEmpty) return;
    _entries.clear();
    unawaited(_write());
  }

  void _scheduleFlush() {
    if (_flushTimer != null) return;
    _flushTimer = Timer(const Duration(seconds: 3), () {
      _flushTimer = null;
      unawaited(_write());
    });
  }

  Future<void> _write() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = json.encode([
        for (final e in _entries)
          {'key': e.key, 'name': e.name},
      ]);
      await prefs.setString(_prefsKey, raw);
    } catch (_) {
      // 写入失败不影响播放
    }
  }
}
