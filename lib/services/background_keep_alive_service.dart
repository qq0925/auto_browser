import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 跨平台后台运行保活调度服务
/// - Android：控制原生 ScriptForegroundService（前台常驻通知 + PARTIAL_WAKE_LOCK + 电池优化引导）
/// - iOS：在脚本执行期间切后台时通过 beginBackgroundTask 申请系统合规短时缓冲（约 25~30 秒）
/// - Windows/其他平台：自动安全跳过（桌面端最小化本身可继续执行）
class BackgroundKeepAliveService {
  BackgroundKeepAliveService._();

  static const MethodChannel channel =
      MethodChannel('com.example.auto_browser/background_keep_alive');

  static bool _isEnabled = true;
  static int _activeExecutionCount = 0;
  static int _activeDownloadCount = 0;
  static bool _isNativeRunning = false;

  static bool get isEnabled => _isEnabled;
  static int get activeExecutionCount => _activeExecutionCount;
  static int get activeDownloadCount => _activeDownloadCount;
  static bool get isKeepAliveActive => _isNativeRunning;

  /// 更新全局后台保活总开关，并立即同步原生保活状态
  static Future<void> setEnabled(bool enabled) async {
    _isEnabled = enabled;
    await _sync();
  }

  /// 同步当前并发运行中的脚本窗口数，自动启停或更新原生保活状态
  static Future<void> syncExecutionCount(int count) async {
    _activeExecutionCount = count < 0 ? 0 : count;
    await _sync();
  }

  /// 同步当前活跃下载任务数（下载中 / 排队中），保证下载期间切后台不被系统轻易冻结
  static Future<void> syncDownloadCount(int count) async {
    final normalized = count < 0 ? 0 : count;
    if (_activeDownloadCount == normalized) return;
    _activeDownloadCount = normalized;
    await _sync();
  }

  static bool get _supportsNativeChannel =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  static Future<void> _sync() async {
    final scriptRunning = _isEnabled && _activeExecutionCount > 0;
    final downloadRunning = _activeDownloadCount > 0;
    final shouldRun = scriptRunning || downloadRunning;
    if (shouldRun) {
      late final String title;
      late final String text;
      if (scriptRunning && downloadRunning) {
        title = 'Auok 后台运行中';
        text = '$_activeExecutionCount 个脚本与 $_activeDownloadCount 个下载任务进行中，点击返回应用';
      } else if (downloadRunning) {
        title = 'Auok 后台下载中';
        text = '正在后台下载 $_activeDownloadCount 个文件，点击返回应用';
      } else {
        title = 'Auok脚本后台运行中';
        text = _activeExecutionCount > 1
            ? '当前有 $_activeExecutionCount 个窗口正在后台执行任务，点击返回应用'
            : '正在后台执行脚本任务，点击返回应用';
      }
      final method = _isNativeRunning ? 'updateKeepAlive' : 'startKeepAlive';
      _isNativeRunning = true;
      if (_supportsNativeChannel) {
        try {
          await channel.invokeMethod<bool>(method, {
            'title': title,
            'text': text,
          });
        } catch (e) {
          debugPrint('KeepAlive $method skipped/failed: $e');
        }
      }
    } else if (_isNativeRunning) {
      _isNativeRunning = false;
      if (_supportsNativeChannel) {
        try {
          await channel.invokeMethod<bool>('stopKeepAlive');
        } catch (e) {
          debugPrint('KeepAlive stopKeepAlive skipped/failed: $e');
        }
      }
    }
  }

  /// 查询当前是否已被系统加入电池优化白名单（仅 Android 有效）
  static Future<bool> isIgnoringBatteryOptimizations() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final res = await channel.invokeMethod<bool>(
        'isIgnoringBatteryOptimizations',
      );
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 拉起系统电池优化白名单设置页（仅 Android 有效）
  static Future<bool> requestIgnoreBatteryOptimizations() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final res = await channel.invokeMethod<bool>(
        'requestIgnoreBatteryOptimizations',
      );
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 重置内部状态（仅供单元测试隔离）
  @visibleForTesting
  static void resetForTest() {
    _isEnabled = true;
    _activeExecutionCount = 0;
    _activeDownloadCount = 0;
    _isNativeRunning = false;
  }
}
