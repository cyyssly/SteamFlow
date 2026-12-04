import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:media_kit/media_kit.dart';

typedef _MpvSetPropertyStringNative =
    Int32 Function(Pointer<Void> ctx, Pointer<Utf8> name, Pointer<Utf8> value);
typedef _MpvSetPropertyStringDart =
    int Function(Pointer<Void> ctx, Pointer<Utf8> name, Pointer<Utf8> value);

/// 通过 libmpv 的 C API 统一所有视频的播放声音大小。
///
/// 使用 mpv 的 `loudnorm` 音频滤镜：把每个视频的响度动态拉到目标值，
/// 从而连续播放不同音量的视频时不会出现忽大忽小的情况。
/// 目标响度为 -16 LUFS（参考 EBU R128 相近的感知响度）。
///
/// 开关由设置页控制：关闭时写入 `audio-filter=`（mpv 默认空滤镜），
/// 开启时写入 `audio-filter=loudnorm=...` 生效。
///
/// 取不到 FFI 时静默降级（不影响播放器本身）。
class AudioLoudnormService {
  AudioLoudnormService._();

  static final AudioLoudnormService instance = AudioLoudnormService._();

  _MpvSetPropertyStringDart? _setPropertyString;
  bool _resolved = false;

  /// 目标响度（LUFS）。-16 LUFS 是常见的播放器参考值，
  /// 比 -18 LUFS 稍大，避免低声量被过度放大。
  static const double _targetLufs = -16.0;

  _MpvSetPropertyStringDart? _resolve() {
    if (_resolved) return _setPropertyString;
    _resolved = true;

    for (final name in _libraryNames()) {
      try {
        final lib = DynamicLibrary.open(name);
        _setPropertyString = lib
            .lookupFunction<
              _MpvSetPropertyStringNative,
              _MpvSetPropertyStringDart
            >('mpv_set_property_string');
        return _setPropertyString;
      } catch (_) {
        // 名称不在搜索路径时继续尝试下一个；全部失败则放弃
      }
    }
    return null;
  }

  /// 当前 FFI 可用性（不触发修复）。
  bool get isAvailable => _resolve() != null;

  /// 检测并尝试修复 FFI 句柄：强制清空缓存后重新打开库。
  ///
  /// 返回 true 表示修复成功；false 表示仍解析失败，调用方应保持开关关闭。
  bool repair() {
    _resolved = false;
    _setPropertyString = null;
    if (_resolve() != null) return true;
    return false;
  }

  List<String> _libraryNames() {
    if (Platform.isWindows) {
      return const ['libmpv-2.dll', 'mpv-2.dll', 'mpv-1.dll'];
    }
    if (Platform.isAndroid) {
      return const ['libmpv.so', 'libmpv.so.2', 'libmpv.so.1'];
    }
    return const [];
  }

  /// 把统一音量状态写入指定播放器的 libmpv 实例。
  Future<void> applyToPlayer(Player player, bool enabled) async {
    final setProperty = _resolve();
    if (setProperty == null) return;

    final int address;
    try {
      address = await player.handle;
    } catch (_) {
      return;
    }
    if (address == 0) return;

    final ctx = Pointer<Void>.fromAddress(address);
    if (enabled) {
      _set(
        ctx,
        setProperty,
        'audio-filter',
        'loudnorm=measured_I=$_targetLufs:measured_TP=-1.5:measured_LRA=11:offset=0:linear=false:true:true',
      );
    } else {
      _set(ctx, setProperty, 'audio-filter', '');
    }
  }

  void _set(
    Pointer<Void> ctx,
    _MpvSetPropertyStringDart setProperty,
    String name,
    String value,
  ) {
    final namePtr = name.toNativeUtf8();
    final valuePtr = value.toNativeUtf8();
    try {
      setProperty(ctx, namePtr, valuePtr);
    } finally {
      calloc.free(namePtr);
      calloc.free(valuePtr);
    }
  }
}
