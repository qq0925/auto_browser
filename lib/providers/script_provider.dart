import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import '../models/script.dart';
import '../services/background_keep_alive_service.dart';
import '../services/script_executor.dart';
import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../models/browser_tab.dart';

class ScriptProvider extends ChangeNotifier {
  BrowserTab? _currentTab;
  final ScriptExecutor _executor = ScriptExecutor();
  final FlutterLocalNotificationsPlugin _flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  late final Future<void> _initFuture;
  bool _isDisposed = false;

  ScriptProvider() {
    _initFuture = Future.wait([_init(), _loadScripts()]).then((_) {});
  }

  /// 供启动流程与自动化测试显式等待异步初始化完成
  Future<void> ensureInitialized() => _initFuture;

  Future<void> _init() async {
    if (Platform.isWindows) {
      // Windows 平台使用本地日志，跳过移动端通知插件初始化
      return;
    }

    try {
      // Initialize Local Notifications
      const AndroidInitializationSettings initializationSettingsAndroid =
          AndroidInitializationSettings('@mipmap/ic_launcher');
      final DarwinInitializationSettings initializationSettingsDarwin =
          DarwinInitializationSettings();
      final LinuxInitializationSettings initializationSettingsLinux =
          LinuxInitializationSettings(defaultActionName: 'Open notification');
      final InitializationSettings initializationSettings =
          InitializationSettings(
        android: initializationSettingsAndroid,
        iOS: initializationSettingsDarwin,
        macOS: initializationSettingsDarwin,
        linux: initializationSettingsLinux,
      );
      await _flutterLocalNotificationsPlugin.initialize(initializationSettings);

      // Request permissions for iOS
      final platform =
          _flutterLocalNotificationsPlugin.resolvePlatformSpecificImplementation<
              IOSFlutterLocalNotificationsPlugin>();
      await platform?.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
    } catch (e) {
      debugPrint('初始化通知插件失败: $e');
    }
  }

  bool _isRecording = false;
  // Removed global _isExecuting - now using per-tab isExecutingScript
  bool _isPaused = false;
  final int _currentScriptIndex = 0;
  int _executionDelay = 1000;
  int _originalLoopCount = 1;
  int _remainingLoopCount = 1;
  TimeUnit _delayTimeUnit = TimeUnit.milliseconds;
  String _executionMode = '极速'; // 全局执行模式：极速 / 稳定

  final int _successCount = 0;
  final int _failureCount = 0;
  int _activeExecutionCount = 0; // 当前并发运行中的标签页数量（用于管理屏幕常亮）

  TimeUnit _parseTimeUnit(String? label) {
    if (label == null || label.isEmpty) return TimeUnit.milliseconds;
    return TimeUnit.values.firstWhere(
      (u) => u.label == label,
      orElse: () => TimeUnit.milliseconds,
    );
  }

  Future<void> Function({
    BrowserTab? targetTab,
    String? preNavToken,
    String? preUrl,
    int? preLoadStartEpoch,
    int? preLoadStopEpoch,
    int probeWindowMs,
  })? _waitForPageLoadCallback;

  Timer? _executionNotifyTimer;
  int _lastExecutionNotifyMs = 0;

  void _safeNotifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  void _emitRecordedAction(String actionDescription) {
    if (!_isDisposed && !_lastRecordedActionController.isClosed) {
      _lastRecordedActionController.add(actionDescription);
    }
  }

  void _notifyExecutionThrottled() {
    if (_isDisposed) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastExecutionNotifyMs >= 80) {
      _executionNotifyTimer?.cancel();
      _executionNotifyTimer = null;
      _lastExecutionNotifyMs = nowMs;
      _safeNotifyListeners();
      return;
    }
    _executionNotifyTimer ??= Timer(const Duration(milliseconds: 80), () {
      _executionNotifyTimer = null;
      _lastExecutionNotifyMs = DateTime.now().millisecondsSinceEpoch;
      _safeNotifyListeners();
    });
  }

  // Get scripts from current tab
  List<Script> get scripts => _currentTab?.scripts ?? [];
  BrowserTab? get currentTab => _currentTab;
  bool get isRecording => _isRecording;

  bool get isExecuting => _currentTab?.isExecutingScript ?? false;
  bool get isPaused => _currentTab?.isPaused ?? _isPaused;
  int get currentScriptIndex =>
      _currentTab?.currentScriptIndex ?? _currentScriptIndex;
  int get executionDelay =>
      (_currentTab != null && _currentTab!.hasCustomExecutionConfig)
          ? _currentTab!.executionDelay
          : _executionDelay;
  int get originalLoopCount =>
      (_currentTab != null && _currentTab!.hasCustomExecutionConfig)
          ? _currentTab!.originalLoopCount
          : _originalLoopCount;
  int get remainingLoopCount =>
      _currentTab?.remainingLoopCount ?? _remainingLoopCount;
  int get completedLoopCount => _currentTab?.completedLoopCount ?? 0;
  String get completedLoopProgressText {
    final total = originalLoopCount;
    final totalLoopStr = total == 0 ? '∞' : '$total';
    return '$completedLoopCount/$totalLoopStr';
  }
  TimeUnit get delayTimeUnit =>
      (_currentTab != null && _currentTab!.hasCustomExecutionConfig)
          ? _parseTimeUnit(_currentTab!.delayTimeUnit)
          : _delayTimeUnit;
  String get executionMode =>
      (_currentTab != null && _currentTab!.hasCustomExecutionConfig)
          ? _currentTab!.executionMode
          : _executionMode;
  bool get isFastMode => executionMode == '极速';
  int get successCount => _currentTab?.successCount ?? _successCount;
  int get failureCount => _currentTab?.failureCount ?? _failureCount;
  String? get currentScriptFilePath => _currentTab?.scriptFilePath;

  // 跨步骤动态变量字典（优先读写当前标签页独立变量表，实现多标签并发隔离）
  final Map<String, String> _variables = {};
  Map<String, String> get variables =>
      Map.unmodifiable(_currentTab?.variables ?? _variables);

  void setVariable(String key, String value) {
    final targetVariables = _currentTab?.variables ?? _variables;
    targetVariables[key] = value;
    _safeNotifyListeners();
  }

  void clearVariables() {
    final targetVariables = _currentTab?.variables ?? _variables;
    targetVariables.clear();
    _safeNotifyListeners();
  }

  void setWaitForPageLoadCallback(
      Future<void> Function({
        BrowserTab? targetTab,
        String? preNavToken,
        String? preUrl,
        int? preLoadStartEpoch,
        int? preLoadStopEpoch,
        int probeWindowMs,
      }) callback) {
    _waitForPageLoadCallback = callback;
  }

  final Set<BrowserTab> _recordedTabs = {};

  void setCurrentTab(BrowserTab? tab) {
    _currentTab = tab;
    // 录制期间切换到其他已打开标签页时，立即补注入录制监听器，防止新标签页点击被漏录
    if (_isRecording &&
        tab != null &&
        !tab.isExecutingScript &&
        tab.controller != null) {
      _recordedTabs.add(tab);
      unawaited(tab.controller!.evaluateJavascript(source: recordingJs));
      unawaited(tab.controller!.addUserScript(userScript: recordingUserScript));
    }
    _safeNotifyListeners();
  }

  Future<void> _loadScripts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_isDisposed) return;

      // Load global settings only (scripts are now tab-specific)
      _executionDelay = prefs.getInt('script_global_delay') ?? 1000;
      _originalLoopCount = prefs.getInt('script_global_loop') ?? 1;
      final unitIndex = prefs.getInt('script_global_unit') ?? 0;
      if (unitIndex >= 0 && unitIndex < TimeUnit.values.length) {
        _delayTimeUnit = TimeUnit.values[unitIndex];
      }
      final savedMode = prefs.getString('script_global_mode');
      _executionMode = savedMode == '稳定' ? '稳定' : '极速';
      _currentTab?.executionMode = _executionMode;
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('Error loading global settings: $e');
    }
  }

  Future<void> _saveScripts() async {
    try {
      final prefs = await SharedPreferences.getInstance();

      // Save global settings only (scripts are now tab-specific)
      await prefs.setInt('script_global_delay', _executionDelay);
      await prefs.setInt('script_global_loop', _originalLoopCount);
      await prefs.setInt('script_global_unit', _delayTimeUnit.index);
      await prefs.setString('script_global_mode', _executionMode);
    } catch (e) {
      debugPrint('Error saving global settings: $e');
    }
  }

  void setExecutionDelay(int delay) {
    if (_currentTab?.isExecutingScript ?? false) return;
    _executionDelay = delay;
    if (_currentTab != null) {
      _currentTab!.executionDelay = _executionDelay;
      _currentTab!.delayTimeUnit = _delayTimeUnit.label;
      _currentTab!.hasCustomExecutionConfig = true;
    }
    _saveScripts();
    notifyListeners();
  }

  void setDelayTimeUnit(TimeUnit unit) {
    if (_currentTab?.isExecutingScript ?? false) return;
    _delayTimeUnit = unit;

    if (_currentTab != null) {
      _currentTab!.delayTimeUnit = unit.label;
      _currentTab!.hasCustomExecutionConfig = true;
    }
    _saveScripts();
    notifyListeners();
  }

  void setExecutionMode(String mode) {
    if (_currentTab?.isExecutingScript ?? false) return;
    final normalized = mode == '稳定' ? '稳定' : '极速';
    _executionMode = normalized;
    if (_currentTab != null) {
      _currentTab!.executionMode = normalized;
      _currentTab!.hasCustomExecutionConfig = true;
    }
    _saveScripts();
    notifyListeners();
  }

  void setLoopCount(int count) {
    if (_currentTab?.isExecutingScript ?? false) return;
    _originalLoopCount = count;
    _remainingLoopCount = count;
    if (_currentTab != null) {
      _currentTab!.originalLoopCount = count;
      _currentTab!.remainingLoopCount = count;
      _currentTab!.hasCustomExecutionConfig = true;
    }
    _saveScripts();
    notifyListeners();
  }

  UserScript? _recordingUserScript;

  UserScript get recordingUserScript {
    _recordingUserScript ??= UserScript(
      source: recordingJs,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    );
    return _recordingUserScript!;
  }

  Future<void> startRecording() async {
    // Prevent recording while any tab is executing
    if (_currentTab?.isExecutingScript ?? false) return;
    _isRecording = true;
    _ignoreRecordingUntil = null;
    if (_currentTab != null) {
      _recordedTabs.add(_currentTab!);
    }
    _safeNotifyListeners();

    // Inject recording script immediately if controller is available
    final controller = _currentTab?.controller;
    if (controller != null) {
      try {
        await controller.addUserScript(userScript: recordingUserScript);
        await controller.evaluateJavascript(source: recordingJs);
      } catch (_) {}
    }
  }

  void stopRecording() {
    _isRecording = false;
    _ignoreRecordingUntil = null;
    for (final tab in _recordedTabs) {
      try {
        tab.controller?.removeUserScript(userScript: recordingUserScript);
      } catch (_) {}
    }
    _recordedTabs.clear();
    if (_currentTab?.controller != null) {
      try {
        _currentTab!.controller!
            .removeUserScript(userScript: recordingUserScript);
      } catch (_) {}
    }
    _safeNotifyListeners();
  }

  void clearScripts() {
    if (_currentTab != null && !_currentTab!.isExecutingScript) {
      _currentTab!.scripts.clear();
      _currentTab!.scriptFilePath = null;
      notifyListeners();
    }
  }

  void addScript(Script script) {
    if (_currentTab != null && !_currentTab!.isExecutingScript) {
      _currentTab!.scripts.add(script);
      if (_isRecording) {
        _lastRecordTime = DateTime.now();
      }
      notifyListeners();
    }
  }

  void removeScript(int index) {
    if (_currentTab != null &&
        !_currentTab!.isExecutingScript &&
        index >= 0 &&
        index < _currentTab!.scripts.length) {
      _currentTab!.scripts.removeAt(index);
      notifyListeners();
    }
  }

  void toggleScriptEnabled(int index, bool value) {
    if (_currentTab != null &&
        !_currentTab!.isExecutingScript &&
        index >= 0 &&
        index < _currentTab!.scripts.length) {
      _currentTab!.scripts[index].isEnabled = value;
      notifyListeners();
    }
  }

  // Insert script at specific index
  void insertScript(int index, Script script) {
    if (_currentTab != null &&
        !_currentTab!.isExecutingScript &&
        index >= 0 &&
        index <= _currentTab!.scripts.length) {
      _currentTab!.scripts.insert(index, script);
      if (_isRecording) {
        _lastRecordTime = DateTime.now();
      }
      notifyListeners();
    }
  }

  static dynamic _deepCopyValue(dynamic value) {
    if (value is Map) {
      return value.map<String, dynamic>(
          (k, v) => MapEntry(k.toString(), _deepCopyValue(v)));
    }
    if (value is List) {
      return value.map(_deepCopyValue).toList();
    }
    return value;
  }

  // Duplicate (copy) a script
  Script? duplicateScript(int index) {
    if (_currentTab != null &&
        index >= 0 &&
        index < _currentTab!.scripts.length) {
      final original = _currentTab!.scripts[index];
      return Script(
        type: original.type,
        params: Map<String, dynamic>.from(
            _deepCopyValue(original.params) as Map<String, dynamic>),
        isEnabled: original.isEnabled,
        targetScriptPath: original.targetScriptPath,
      );
    }
    return null;
  }

  // Update the script file path for the current tab
  void updateScriptFilePath(String? filePath) {
    if (_currentTab != null) {
      _currentTab!.scriptFilePath = filePath;
      notifyListeners();
    }
  }

  DateTime? _lastRecordTime;
  DateTime? _ignoreRecordingUntil;

  /// 暂时忽略指定时间内的录制消息，防止侧边栏切换、弹窗或悬浮条被误录制
  void temporarilyIgnoreRecording([Duration duration = const Duration(milliseconds: 350)]) {
    if (!_isRecording) return;
    _ignoreRecordingUntil = DateTime.now().add(duration);
  }

  /// 切换侧边栏时设置短时录制屏蔽窗（仅在录制中生效，不再盲目 removeLast 吞掉已有或刚录制的脚本）
  void cancelLastRecordingIfRecent([Duration duration = const Duration(milliseconds: 350)]) {
    if (!_isRecording) return;
    temporarilyIgnoreRecording(duration);
  }

  // Stream controller for last recorded action to trigger UI animation
  final _lastRecordedActionController = StreamController<String>.broadcast();
  Stream<String> get lastRecordedActionStream =>
      _lastRecordedActionController.stream;

  void recordAction(String actionType, [String? detail]) {
    if (!_isRecording) return;

    String actionDescription = '';

    switch (actionType) {
      case '网页后退':
        addScript(Script(type: '网页后退', params: {}, isEnabled: true));
        actionDescription = '网页后退';
        break;
      case '网页前进':
        addScript(Script(type: '网页前进', params: {}, isEnabled: true));
        actionDescription = '网页前进';
        break;
      case '刷新网页':
        addScript(Script(type: '刷新网页', params: {}, isEnabled: true));
        actionDescription = '刷新网页';
        break;
      case '进入网址':
        if (detail != null && detail.isNotEmpty) {
          addScript(
              Script(type: '进入网址', params: {'网址': detail}, isEnabled: true));
          actionDescription = '进入网址: $detail';
        }
        break;
      case '点击图片':
        addScript(Script(type: '点击图片', params: {}, isEnabled: true));
        actionDescription = '点击图片';
        break;
    }

    if (actionDescription.isNotEmpty) {
      _emitRecordedAction(actionDescription);
    }
  }

  void handleScriptMessage(String message) {
    if (!_isRecording) return;
    if (_ignoreRecordingUntil != null &&
        DateTime.now().isBefore(_ignoreRecordingUntil!)) {
      debugPrint('[ScriptRecorder] Discarded recording event during ignore window: $message');
      return;
    }

    final separatorIndex = message.indexOf('|');
    if (separatorIndex == -1) return;

    final type = message.substring(0, separatorIndex);
    final content = message.substring(separatorIndex + 1);

    switch (type) {
      case '点击文字':
        // 解析文字与位置筛选参数（支持结构化 JSON 与传统分隔符格式）
        String text = '';
        int selectionIndex = 1;
        int totalMatches = 1;

        if (content.startsWith('{')) {
          try {
            final data = json.decode(content) as Map<String, dynamic>;
            text = (data['text'] ?? '').toString();
            selectionIndex = (data['index'] as num?)?.toInt() ?? 1;
            totalMatches = (data['total'] as num?)?.toInt() ?? 1;
          } catch (_) {}
        }
        if (text.isEmpty) {
          final parts = content.split('|');
          text = parts[0];
          selectionIndex =
              parts.length > 1 ? (int.tryParse(parts[1]) ?? 1) : 1;
          totalMatches = parts.length > 2
              ? (int.tryParse(parts[2]) ?? 1)
              : selectionIndex;
        }

        final params = <String, dynamic>{
          '点击文本': text,
          '完全匹配': true, // 录制默认完全匹配
        };

        // 智能补全：当页面检测到多个完全匹配文字或指定非首项筛选（如 -1 倒数、0 随机）时，自动填充筛选
        if (totalMatches > 1 || selectionIndex != 1) {
          params['多个筛选'] = selectionIndex;
        }

        addScript(Script(
          type: '点击文字',
          params: params,
          isEnabled: true,
        ));

        final String hint;
        if (selectionIndex == 0) {
          hint = ' (随机)';
        } else if (selectionIndex < 0) {
          hint = ' (倒数第${-selectionIndex}个)';
        } else if (totalMatches > 1) {
          hint = ' (第$selectionIndex个/共$totalMatches个)';
        } else if (selectionIndex > 1) {
          hint = ' (第$selectionIndex个)';
        } else {
          hint = '';
        }
        _emitRecordedAction('点击文字: $text$hint');
        break;

      case '点击提交按钮':
        try {
          final data = json.decode(content) as Map<String, dynamic>;
          final buttonText = data['按钮文本'] as String? ?? '提交';
          final formData = data['表单数据'];
          final hasFormData = formData is Map && formData.isNotEmpty;

          if (!hasFormData) {
            // 空表单提交按钮：若刚刚已录制过同名“点击文字”，保留即可，不再覆盖成无效空“输入框提交”
            final alreadyClicked = _currentTab != null &&
                _currentTab!.scripts.isNotEmpty &&
                _lastRecordTime != null &&
                DateTime.now().difference(_lastRecordTime!) <
                    const Duration(milliseconds: 1200) &&
                _currentTab!.scripts.last.type == '点击文字' &&
                _currentTab!.scripts.last.params['点击文本'] == buttonText;
            if (!alreadyClicked) {
              addScript(Script(
                type: '点击文字',
                params: {'点击文本': buttonText, '完全匹配': true},
                isEnabled: true,
              ));
              _emitRecordedAction('点击文字: $buttonText');
            }
            break;
          }

          // 去重保护：仅当同一次点击在 1.2 秒内先触发了同名“点击文字”紧接着触发表单提交时，自动合并为“输入框提交”
          if (_currentTab != null &&
              _currentTab!.scripts.isNotEmpty &&
              _lastRecordTime != null &&
              DateTime.now().difference(_lastRecordTime!) <
                  const Duration(milliseconds: 1200)) {
            final lastScript = _currentTab!.scripts.last;
            if (lastScript.type == '点击文字' &&
                lastScript.params['点击文本'] == buttonText) {
              _currentTab!.scripts.removeLast();
            }
          }

          addScript(Script(
            type: '输入框提交',
            params: {
              '提交按钮文字': buttonText,
              '表单数据': formData,
            },
            isEnabled: true,
          ));
          _emitRecordedAction('输入框提交: $buttonText');
        } catch (e) {
          debugPrint('Parse submit button data error: $e');
        }
        break;

      case '点击图片':
        addScript(Script(
          type: '点击图片',
          params: {
            '图片地址': content,
          },
          isEnabled: true,
        ));
        _emitRecordedAction('点击图片: $content');
        break;

      case '点击选择器':
        final parts = content.split('|');
        final selector = parts[0];
        final description = parts.length > 1 && parts[1].isNotEmpty
            ? parts[1]
            : selector;

        addScript(Script(
          type: '自定义JS',
          params: {
            'js内容': '''
const el = document.querySelector(${jsonEncode(selector)});
if (el) {
  if (typeof _auokHighlight === 'function') _auokHighlight(el);
  if (typeof _auokSimulateClick === 'function') {
    _auokSimulateClick(el);
  } else if (typeof el.click === 'function') {
    el.click();
  } else {
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
  }
  return true;
}
return false;
'''.trim(),
            '脚本名称': '点击元素 ($description)',
          },
          isEnabled: true,
        ));
        _emitRecordedAction('点击元素: $description');
        break;
    }
  }

  void updateScript(int index, Script script) {
    if (_currentTab != null &&
        !_currentTab!.isExecutingScript &&
        index >= 0 &&
        index < _currentTab!.scripts.length) {
      _currentTab!.scripts[index] = script;
      notifyListeners();
    }
  }

  Future<void> startExecution(
      InAppWebViewController controller, int tabIndex, [BrowserTab? targetTab]) async {
    final executingTab = targetTab ?? _currentTab;
    if (executingTab == null || executingTab.scripts.isEmpty || _isRecording) {
      return;
    }

    // 防重入拦截：若当前标签页已在执行脚本，忽略重复触发
    if (executingTab.isExecutingScript) {
      debugPrint('Tab ${executingTab.id} is already executing script, skipping duplicate start.');
      return;
    }

    // 锁定到目标标签页及其独立运行上下文，避免切换或并发标签页互相污染
    final executingController = executingTab.controller ?? controller;
    final int initialDelay = executingTab.hasCustomExecutionConfig
        ? executingTab.executionDelay
        : _executionDelay;
    final String initialUnitLabel = executingTab.hasCustomExecutionConfig
        ? executingTab.delayTimeUnit
        : _delayTimeUnit.label;
    final int initialLoopCount = executingTab.hasCustomExecutionConfig
        ? executingTab.originalLoopCount
        : _originalLoopCount;
    final String initialMode = executingTab.hasCustomExecutionConfig
        ? executingTab.executionMode
        : _executionMode;
    final String tabTitle =
        (executingTab.customName != null && executingTab.customName!.isNotEmpty)
            ? executingTab.customName!
            : 'Auok浏览器窗口${tabIndex + 1}';

    final int runId = ++executingTab.executionRunId;

    // 初始化当前标签页的独立执行状态与变量表（后续循环统一以 executingTab 为唯一数据源）
    executingTab.isExecutingScript = true;
    executingTab.isPaused = false;
    executingTab.currentScriptIndex = 0;
    executingTab.successCount = 0;
    executingTab.failureCount = 0;
    executingTab.originalLoopCount = initialLoopCount;
    executingTab.remainingLoopCount = initialLoopCount;
    executingTab.executionMode = initialMode;
    executingTab.currentLoopIndex = 1;
    executingTab.completedLoopCount = 0;
    executingTab.executionDelay = initialDelay;
    executingTab.delayTimeUnit = initialUnitLabel;
    executingTab.variables.clear();

    for (var script in executingTab.scripts) {
      script.status = ScriptStatus.idle;
      script.statusMessage = null;
      script.runtimeTargetTime = null;
      script.runtimeTargetTimeSource = null;
    }
    _activeExecutionCount++;
    _safeNotifyListeners();

    // 自动化执行期间自动保持屏幕常亮与原生后台保活服务
    try {
      await WakelockPlus.enable();
    } catch (_) {}
    if (Platform.isAndroid && BackgroundKeepAliveService.isEnabled) {
      unawaited(_ensureAndroidNotificationPermission());
    }
    unawaited(BackgroundKeepAliveService.syncExecutionCount(_activeExecutionCount));

    // Loop execution: 0 means infinite loop, otherwise loop the specified times
    int startScriptIndex = 0;

    bool isRunActive() =>
        !_isDisposed &&
        executingTab.isExecutingScript &&
        executingTab.executionRunId == runId;

    try {
      while (isRunActive()) {
        // Inner loop for current script set
        while (isRunActive() &&
            (executingTab.originalLoopCount == 0 ||
                executingTab.remainingLoopCount > 0)) {
          bool executedActionInPass = false;
          bool executedActionSinceLastJump = false;
          for (var i = startScriptIndex;
              i < executingTab.scripts.length;
              i++) {
            if (!isRunActive()) break;

            // 仅响应当前执行标签页自身的暂停状态，避免波及其他标签页
            while (executingTab.isPaused && isRunActive()) {
              await Future.delayed(const Duration(milliseconds: 100));
            }
            if (!isRunActive()) break;

            executingTab.currentScriptIndex = i;
            if (executingTab == _currentTab) {
              _notifyExecutionThrottled();
            }

            final script = executingTab.scripts[i];
            if (script.isEnabled) {
              final stepController = executingTab.controller ?? executingController;
              await _executor.execute(
                stepController,
                script,
                executionDelay: executingTab.executionDelay,
                fastMode: executingTab.executionMode == '极速',
                variables: executingTab.variables,
                isCancelled: () => !isRunActive(),
                getTabLoadState: () => (
                  isLoading: executingTab.isLoading,
                  startEpoch: executingTab.loadStartEpoch,
                  stopEpoch: executingTab.loadStopEpoch,
                ),
                isEgretGameTab: () => executingTab.isEgretGame,
                onEgretDetected: () {
                  executingTab.isEgretGame = true;
                },
                onActionExecuted: (didExecute) {
                  if (didExecute) {
                    executedActionInPass = true;
                    executedActionSinceLastJump = true;
                  }
                },
                onStatusChanged: (status, message, progress) async {
                  if (!isRunActive()) return;
                  script.status = status;
                  script.statusMessage = message;
                  script.progress = progress;
                  if (status != ScriptStatus.stopped &&
                      status != ScriptStatus.paused &&
                      status != ScriptStatus.failure &&
                      status != ScriptStatus.notification) {
                    if (status == ScriptStatus.success) {
                      executingTab.successCount++;
                    }
                    // 高频执行状态走节流通知，且非当前查看标签页不触发无关前端刷新
                    if (executingTab == _currentTab) {
                      _notifyExecutionThrottled();
                    }
                    return;
                  }

                  if (status == ScriptStatus.success) {
                    executingTab.successCount++;
                  } else if (status == ScriptStatus.failure) {
                    executingTab.failureCount++;
                  } else if (status == ScriptStatus.stopped) {
                    executingTab.isExecutingScript = false;
                    if (script.params['执行完成提醒'] == true) {
                      _showNotification(tabTitle, '脚本已停止');
                    }
                  } else if (status == ScriptStatus.paused) {
                    executingTab.isPaused = true;
                    if (script.params['执行完成提醒'] == true) {
                      _showNotification(tabTitle, '脚本已暂停');
                    }
                  } else if (status == ScriptStatus.notification) {
                    // Handle Notification
                    _showNotification(tabTitle, message ?? '');
                  }

                  _safeNotifyListeners();
                },
                waitForPageLoad: _waitForPageLoadCallback == null
                    ? null
                    : ({
                        preNavToken,
                        preUrl,
                        preLoadStartEpoch,
                        preLoadStopEpoch,
                        probeWindowMs = 80,
                      }) =>
                          _waitForPageLoadCallback!(
                            targetTab: executingTab,
                            preNavToken: preNavToken,
                            preUrl: preUrl,
                            preLoadStartEpoch: preLoadStartEpoch,
                            preLoadStopEpoch: preLoadStopEpoch,
                            probeWindowMs: probeWindowMs,
                          ),
                scripts: executingTab.scripts,
              );

              if (!isRunActive()) break;

              // Handle Script Replacement
              if (script.status == ScriptStatus.replaced &&
                  script.statusMessage != null) {
                try {
                  final newPath = script.statusMessage!;
                  final file = File(newPath);
                  if (await file.exists()) {
                    final content = await file.readAsString();
                    final parsed = parseScriptPackage(content);

                    executingTab.scripts = parsed.scripts;
                    executingTab.scriptFilePath = newPath;
                    if (parsed.hasConfig) {
                      if (parsed.delayMs != null) {
                        executingTab.executionDelay = parsed.delayMs!;
                      }
                      if (parsed.delayUnitLabel != null) {
                        executingTab.delayTimeUnit = parsed.delayUnitLabel!;
                      }
                      if (parsed.loopCount != null) {
                        executingTab.originalLoopCount = parsed.loopCount!;
                        executingTab.remainingLoopCount = parsed.loopCount!;
                      }
                      if (parsed.mode != null) {
                        executingTab.executionMode = parsed.mode!;
                      }
                      executingTab.hasCustomExecutionConfig = true;
                    }
                    i = -1; // Restart loop from beginning of new list
                    _safeNotifyListeners();
                  } else {
                    debugPrint('Replacement script file not found: $newPath');
                  }
                } catch (e) {
                  debugPrint('Script replacement failed: $e');
                }
              }
              // Handle Script Subroutine Call
              else if (script.status == ScriptStatus.callSubroutine &&
                  script.statusMessage != null) {
                try {
                  final newPath = script.statusMessage!;
                  final file = File(newPath);
                  if (await file.exists()) {
                    final content = await file.readAsString();
                    final parsed = parseScriptPackage(content);

                    // Push current state to stack (含完整运行参数，退栈时准确恢复)
                    executingTab.executionStack.add(ExecutionState(
                      scripts: List.from(executingTab.scripts),
                      currentScriptIndex: i,
                      remainingLoopCount: executingTab.remainingLoopCount,
                      originalLoopCount: executingTab.originalLoopCount,
                      executionDelay: executingTab.executionDelay,
                      delayTimeUnit: executingTab.delayTimeUnit,
                      executionMode: executingTab.executionMode,
                      hasCustomExecutionConfig:
                          executingTab.hasCustomExecutionConfig,
                      currentLoopIndex: executingTab.currentLoopIndex,
                      completedLoopCount: executingTab.completedLoopCount,
                      scriptFilePath: executingTab.scriptFilePath,
                    ));

                    // Switch to new scripts
                    executingTab.scripts = parsed.scripts;
                    executingTab.scriptFilePath = newPath;

                    final subLoopCount = parsed.loopCount ?? 1;
                    executingTab.originalLoopCount = subLoopCount;
                    executingTab.remainingLoopCount = subLoopCount;
                    if (parsed.delayMs != null) {
                      executingTab.executionDelay = parsed.delayMs!;
                    }
                    if (parsed.delayUnitLabel != null) {
                      executingTab.delayTimeUnit = parsed.delayUnitLabel!;
                    }
                    if (parsed.mode != null) {
                      executingTab.executionMode = parsed.mode!;
                    }

                    i = -1; // Restart loop from beginning of new list
                    _safeNotifyListeners();
                  } else {
                    debugPrint('Subroutine script file not found: $newPath');
                  }
                } catch (e) {
                  debugPrint('Script subroutine call failed: $e');
                }
              }
              // Handle Jump Script
              else if (script.status == ScriptStatus.jump &&
                  script.statusMessage != null) {
                final targetIndex = int.tryParse(script.statusMessage!);
                if (targetIndex != null) {
                  // Adjust for 0-based index (User input is 1-based)
                  final adjustedIndex = targetIndex - 1;
                  if (adjustedIndex >= 0 &&
                      adjustedIndex < executingTab.scripts.length) {
                    // 向回循环跳转且本轮跳转前全为跳过时微让步 30ms，避免未渲染期高速死循环抢占 WebView 渲染线程
                    if (adjustedIndex <= i && !executedActionSinceLastJump) {
                      await Future.delayed(const Duration(milliseconds: 30));
                    }
                    executedActionSinceLastJump = false;
                    // Set i to adjustedIndex - 1 because the loop will increment it
                    i = adjustedIndex - 1;
                    if (executingTab == _currentTab) {
                      _notifyExecutionThrottled();
                    }
                  } else {
                    debugPrint('Invalid jump index: $targetIndex');
                  }
                }
              }
            }

            // Global delay between scripts is now handled inside execute (before execution)
            // so we don't need it here.
          }

          // Reset startScriptIndex for next loop iteration
          startScriptIndex = 0;

          // 一轮完整循环正常执行结束（未中途停止）后再累加完整循环计数并刷新界面
          if (isRunActive()) {
            executingTab.completedLoopCount++;
            executingTab.currentLoopIndex++;
            if (executingTab.originalLoopCount > 0) {
              executingTab.remainingLoopCount--;
            }
            _safeNotifyListeners();
          }

          // 若整轮扫描没有任何步骤命中操作（全跳过）且即将进入下一轮循环，微让步 30ms 避免空转打满 CPU
          if (isRunActive() &&
              !executedActionInPass &&
              (executingTab.originalLoopCount == 0 ||
                  executingTab.remainingLoopCount > 0)) {
            await Future.delayed(const Duration(milliseconds: 30));
          }
        }

        // Current script set finished. Check stack.
        if (isRunActive() && executingTab.executionStack.isNotEmpty) {
          final state = executingTab.executionStack.removeLast();
          executingTab.scripts = state.scripts;
          executingTab.remainingLoopCount = state.remainingLoopCount;
          if (state.originalLoopCount != null) {
            executingTab.originalLoopCount = state.originalLoopCount!;
          }
          if (state.executionDelay != null) {
            executingTab.executionDelay = state.executionDelay!;
          }
          if (state.delayTimeUnit != null) {
            executingTab.delayTimeUnit = state.delayTimeUnit!;
          }
          if (state.executionMode != null) {
            executingTab.executionMode = state.executionMode!;
          }
          if (state.hasCustomExecutionConfig != null) {
            executingTab.hasCustomExecutionConfig =
                state.hasCustomExecutionConfig!;
          }
          if (state.currentLoopIndex != null) {
            executingTab.currentLoopIndex = state.currentLoopIndex!;
          }
          if (state.completedLoopCount != null) {
            executingTab.completedLoopCount = state.completedLoopCount!;
          }
          executingTab.scriptFilePath = state.scriptFilePath;

          // Resume from next script
          startScriptIndex = state.currentScriptIndex + 1;

          _safeNotifyListeners();
        } else {
          break; // Really finished
        }
      }
    } finally {
      // 仅清理仍属于本次 runId 的标签页执行态，防止快速停止后重启的新任务被误清
      if (executingTab.executionRunId == runId) {
        executingTab.isExecutingScript = false;
        executingTab.isPaused = false;
        executingTab.currentScriptIndex = 0;
        executingTab.executionStack.clear();
      }

      if (_activeExecutionCount > 0) {
        _activeExecutionCount--;
      }
      unawaited(BackgroundKeepAliveService.syncExecutionCount(_activeExecutionCount));
      if (_activeExecutionCount == 0) {
        _executionNotifyTimer?.cancel();
        _executionNotifyTimer = null;
        try {
          await WakelockPlus.disable();
        } catch (_) {}
      }
      _safeNotifyListeners();
    }
  }

  void stopExecution([BrowserTab? tab]) {
    final targetTab = tab ?? _currentTab;
    if (targetTab != null) {
      targetTab.isExecutingScript = false;
      targetTab.isPaused = false;
    } else {
      _isPaused = false;
    }
    if (_activeExecutionCount == 0) {
      _executionNotifyTimer?.cancel();
      _executionNotifyTimer = null;
      try {
        WakelockPlus.disable();
      } catch (_) {}
    }
    notifyListeners();
  }

  void pauseExecution([BrowserTab? tab]) {
    final targetTab = tab ?? _currentTab;
    if (targetTab != null) {
      targetTab.isPaused = true;
    } else {
      _isPaused = true;
    }
    notifyListeners();
  }

  void resumeExecution([BrowserTab? tab]) {
    final targetTab = tab ?? _currentTab;
    if (targetTab != null) {
      targetTab.isPaused = false;
    } else {
      _isPaused = false;
    }
    notifyListeners();
  }

  /// 群控：批量启动指定标签页中的可执行脚本
  int startBatchExecution(List<BrowserTab> targetTabs, List<BrowserTab> allTabs) {
    int count = 0;
    for (final tab in targetTabs) {
      if (tab.isExecutingScript || tab.scripts.isEmpty || tab.controller == null) {
        continue;
      }
      final idx = allTabs.indexOf(tab);
      if (idx == -1) continue;
      startExecution(tab.controller!, idx, tab);
      count++;
    }
    return count;
  }

  /// 群控：批量暂停或恢复指定标签页的脚本执行
  int pauseOrResumeBatch(List<BrowserTab> targetTabs, {required bool pause}) {
    int count = 0;
    for (final tab in targetTabs) {
      if (!tab.isExecutingScript) continue;
      if (pause && !tab.isPaused) {
        pauseExecution(tab);
        count++;
      } else if (!pause && tab.isPaused) {
        resumeExecution(tab);
        count++;
      }
    }
    return count;
  }

  /// 群控：批量停止指定标签页的脚本执行
  int stopBatchExecution(List<BrowserTab> targetTabs) {
    int count = 0;
    for (final tab in targetTabs) {
      if (!tab.isExecutingScript) continue;
      stopExecution(tab);
      count++;
    }
    return count;
  }

  /// 群控：将源标签页的脚本队列与运行参数深拷贝同步到选定目标标签页（跳过正在执行中的窗口）
  int cloneScriptsAndConfigToTabs({
    required BrowserTab sourceTab,
    required List<BrowserTab> targetTabs,
    bool copyExecutionConfig = true,
  }) {
    final sourceDelay = sourceTab.hasCustomExecutionConfig
        ? sourceTab.executionDelay
        : _executionDelay;
    final sourceUnit = sourceTab.hasCustomExecutionConfig
        ? sourceTab.delayTimeUnit
        : _delayTimeUnit.label;
    final sourceLoop = sourceTab.hasCustomExecutionConfig
        ? sourceTab.originalLoopCount
        : _originalLoopCount;
    final sourceMode = sourceTab.hasCustomExecutionConfig
        ? sourceTab.executionMode
        : _executionMode;

    int synced = 0;
    for (final tab in targetTabs) {
      if (tab == sourceTab || tab.isExecutingScript) continue;
      tab.scripts = sourceTab.scripts
          .map((s) => Script.fromMap(jsonDecode(jsonEncode(s.toMap()))))
          .toList();
      tab.scriptFilePath = sourceTab.scriptFilePath;
      if (copyExecutionConfig) {
        tab.executionDelay = sourceDelay;
        tab.delayTimeUnit = sourceUnit;
        tab.originalLoopCount = sourceLoop;
        tab.remainingLoopCount = sourceLoop;
        tab.executionMode = sourceMode;
        tab.hasCustomExecutionConfig = true;
      }
      synced++;
    }
    if (synced > 0) {
      _saveScripts();
      _safeNotifyListeners();
    }
    return synced;
  }

  /// 定时计划任务触发入口：按配置先刷新页面（并等待加载完成）再启动脚本
  Future<void> triggerScheduledExecution(
    BrowserTab tab,
    List<BrowserTab> allTabs,
  ) async {
    if (_isDisposed || tab.isExecutingScript || tab.scripts.isEmpty) return;
    final ctrl = tab.controller;
    if (ctrl == null) return;

    if (tab.scheduleRefreshBeforeRun) {
      try {
        tab.markLoadStarted();
        await ctrl.reload();
        await tab.waitForLoadStopEvent(timeout: const Duration(seconds: 6));
      } catch (_) {}
    }

    if (_isDisposed || tab.isExecutingScript) return;
    final idx = allTabs.indexOf(tab);
    if (idx != -1 && tab.controller != null) {
      startExecution(tab.controller!, idx, tab);
    }
  }

  Future<void> _ensureAndroidNotificationPermission() async {
    try {
      final androidPlugin = _flutterLocalNotificationsPlugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.requestNotificationsPermission();
    } catch (_) {}
  }

  String exportScript() {
    if (_currentTab == null) return '[]';

    final List<Map<String, dynamic>> jsonList = [];
    final unit = delayTimeUnit;

    // 导出当前标签页实际生效的运行参数配置
    jsonList.add({
      '脚本类型': '全局设置',
      '执行延迟': executionDelay ~/ unit.multiplier,
      '时间单位': unit.label,
      '循环次数': originalLoopCount,
      '模式': executionMode,
    });

    for (var script in _currentTab!.scripts) {
      if (script.isEnabled) {
        jsonList.add(script.toUserMap());
      }
    }

    return json.encode(jsonList);
  }

  Future<void> _showNotification(String title, String body) async {
    if (Platform.isWindows) return;
    try {
      const AndroidNotificationDetails androidPlatformChannelSpecifics =
          AndroidNotificationDetails(
        'script_notification_channel',
        'Script Notifications',
        channelDescription: 'Notifications from scripts',
        importance: Importance.max,
        priority: Priority.high,
        ticker: 'Script Notification',
      );
      const DarwinNotificationDetails darwinPlatformSpecifics =
          DarwinNotificationDetails(
        presentAlert: true,
        presentBadge: true,
        presentSound: true,
      );
      const NotificationDetails platformChannelSpecifics = NotificationDetails(
        android: androidPlatformChannelSpecifics,
        iOS: darwinPlatformSpecifics,
        macOS: darwinPlatformSpecifics,
      );
      await _flutterLocalNotificationsPlugin.show(
        DateTime.now().millisecondsSinceEpoch ~/ 1000,
        title,
        body,
        platformChannelSpecifics,
      );
    } catch (e) {
      debugPrint('Notification failed: $e');
    }
  }

  /// 统一解析 JSON 脚本包并剥离「全局设置」头，避免各导入/替换/子程序路径行为不一致
  ({
    List<Script> scripts,
    bool hasConfig,
    int? delayMs,
    TimeUnit? delayUnit,
    String? delayUnitLabel,
    int? loopCount,
    String? mode,
  }) parseScriptPackage(String content) {
    final List<dynamic> jsonList = json.decode(content);
    final List<Script> parsedScripts = [];
    bool hasConfig = false;
    int? delayMs;
    TimeUnit? delayUnit;
    String? delayUnitLabel;
    int? loopCount;
    String? mode;

    for (var item in jsonList) {
      if (item is! Map<String, dynamic>) continue;
      final type = item['脚本类型'];
      if (type == '全局设置') {
        hasConfig = true;
        final delay = (item['执行延迟'] as num?)?.toInt() ?? 1000;
        final unitLabel = item['时间单位'] as String?;
        final parsedUnit = _parseTimeUnit(unitLabel);
        delayUnit = parsedUnit;
        delayUnitLabel = parsedUnit.label;
        delayMs = delay * parsedUnit.multiplier;
        if (item.containsKey('循环次数')) {
          loopCount = (item['循环次数'] as num?)?.toInt() ?? 1;
        }
        if (item.containsKey('模式')) {
          mode = item['模式'] == '稳定' ? '稳定' : '极速';
        }
      } else {
        try {
          parsedScripts.add(Script.fromUserMap(item));
        } catch (e) {
          debugPrint('Parse script item error: $e');
        }
      }
    }

    return (
      scripts: parsedScripts,
      hasConfig: hasConfig,
      delayMs: delayMs,
      delayUnit: delayUnit,
      delayUnitLabel: delayUnitLabel,
      loopCount: loopCount,
      mode: mode,
    );
  }

  /// 将脚本内容批量导入到指定的标签页（运行参数仅作用于目标标签页，不污染全局/其他标签页）
  void importScriptToTab(String content, BrowserTab tab, [String? filePath]) {
    if (tab.isExecutingScript) return;
    try {
      final parsed = parseScriptPackage(content);
      tab.scripts
        ..clear()
        ..addAll(parsed.scripts);
      if (filePath != null) {
        tab.scriptFilePath = filePath;
      }

      if (parsed.hasConfig) {
        if (parsed.delayMs != null) tab.executionDelay = parsed.delayMs!;
        if (parsed.delayUnitLabel != null) {
          tab.delayTimeUnit = parsed.delayUnitLabel!;
        }
        if (parsed.loopCount != null) {
          tab.originalLoopCount = parsed.loopCount!;
          tab.remainingLoopCount = parsed.loopCount!;
        }
        if (parsed.mode != null) tab.executionMode = parsed.mode!;
        tab.hasCustomExecutionConfig = true;
      }
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('Import script to tab error: $e');
    }
  }

  void importScript(String content) {
    if (_currentTab == null || _currentTab!.isExecutingScript) return;

    try {
      final parsed = parseScriptPackage(content);
      _currentTab!.scripts
        ..clear()
        ..addAll(parsed.scripts);

      if (parsed.hasConfig) {
        if (parsed.delayUnit != null) _delayTimeUnit = parsed.delayUnit!;
        if (parsed.delayMs != null) _executionDelay = parsed.delayMs!;
        if (parsed.delayUnitLabel != null) {
          _currentTab!.delayTimeUnit = parsed.delayUnitLabel!;
        }
        if (parsed.delayMs != null) {
          _currentTab!.executionDelay = parsed.delayMs!;
        }
        if (parsed.loopCount != null) {
          _originalLoopCount = parsed.loopCount!;
          _remainingLoopCount = parsed.loopCount!;
          _currentTab!.originalLoopCount = parsed.loopCount!;
          _currentTab!.remainingLoopCount = parsed.loopCount!;
        }
        if (parsed.mode != null) {
          _executionMode = parsed.mode!;
          _currentTab!.executionMode = parsed.mode!;
        }
        _currentTab!.hasCustomExecutionConfig = true;
      }
      _saveScripts();
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('Import script error: $e');
      // Fallback to old line-by-line format if JSON decode fails
      _importScriptLegacy(content);
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    if (_currentTab != null && _currentTab!.isExecutingScript) {
      _currentTab!.isExecutingScript = false;
      _currentTab!.isPaused = false;
    }
    _activeExecutionCount = 0;
    unawaited(BackgroundKeepAliveService.syncExecutionCount(0));
    _executionNotifyTimer?.cancel();
    _executionNotifyTimer = null;
    _recordedTabs.clear();
    _lastRecordedActionController.close();
    super.dispose();
  }

  void _importScriptLegacy(String content) {
    if (_currentTab == null) return;

    try {
      final lines = content.split('\n');
      _currentTab!.scripts.clear();

      for (var line in lines) {
        if (line.trim().isEmpty) continue;
        try {
          final script = Script.fromJson(line);
          if (script.type == '全局变量') {
            // Legacy global settings logic
            final delay = script.params['执行延迟'] as int;
            final unitLabel = script.params['时间单位'] as String;
            final loop = script.params['循环次数'] as int;
            _delayTimeUnit = TimeUnit.values.firstWhere(
              (u) => u.label == unitLabel,
              orElse: () => TimeUnit.milliseconds,
            );
            _executionDelay = delay * _delayTimeUnit.multiplier;
            _originalLoopCount = loop;
          } else {
            _currentTab!.scripts.add(script);
          }
        } catch (e) {
          debugPrint('Legacy parse error: $e');
        }
      }
      _saveScripts();
      notifyListeners();
    } catch (e) {
      debugPrint('Legacy import error: $e');
    }
  }

  static const String recordingJs = r'''
    (function() {
      if (window._auokRecorderInjected) return;
      window._auokRecorderInjected = true;

      function postMessage(msg) {
        if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
          window.flutter_inappwebview.callHandler('ScriptRunner', msg);
        } else if (window.ScriptRunner) {
          // Fallback for older versions or different configs
          window.ScriptRunner.postMessage(msg);
        }
      }

      // Helper to collect form data
      function collectFormData(form) {
        let formData = {};
        let inputs = form.querySelectorAll('input, textarea, select');
        
        inputs.forEach(function(input) {
          if (input.type === 'hidden' || 
              input.type === 'button' || 
              input.type === 'submit' ||
              input.type === 'reset' ||
              input.type === 'image') {
            return;
          }
          
          if (input.name) {
            formData[input.name] = input.value;
          } else if (input.id) {
             // Fallback to ID if name is missing
             formData[input.id] = input.value;
          }
        });
        return formData;
      }

      var lastFormSubmitTime = 0;
      var lastClickedSubmitBtn = null;
      var lastClickedSubmitBtnTime = 0;

      // 1. Capture Form Submit
      document.addEventListener('submit', function(e) {
        let form = e.target;
        if (!form) return;
        lastFormSubmitTime = Date.now();
        let formData = collectFormData(form);
        
        // 优先从标准 SubmitEvent.submitter 或最近点击的提交按钮获取按钮文本
        let submitBtn = e.submitter ||
          ((Date.now() - lastClickedSubmitBtnTime < 500 && lastClickedSubmitBtn && (!form.contains || form.contains(lastClickedSubmitBtn)))
            ? lastClickedSubmitBtn
            : null) ||
          (form.querySelector ? form.querySelector('button[type="submit"], input[type="submit"]') : null);
        let buttonText = '提交';
        if (submitBtn) {
           buttonText = submitBtn.value || submitBtn.innerText || submitBtn.textContent || '提交';
        }

        let data = {
          '按钮文本': buttonText.trim(),
          '表单数据': formData
        };
        postMessage('点击提交按钮|' + JSON.stringify(data));
      }, true);

      // 2. Capture Enter Key on Inputs
      document.addEventListener('keydown', function(e) {
        if (e.key === 'Enter') {
          let target = e.target;
          if (target && target.tagName === 'INPUT') {
            let form = target.closest ? target.closest('form') : null;
            if (form) {
              setTimeout(function() {
                 // 若原生 submit 事件已触发，则跳过重复录制
                 if (Date.now() - lastFormSubmitTime < 350) return;
                 let formData = collectFormData(form);
                 let data = {
                   '按钮文本': 'Enter键提交',
                   '表单数据': formData
                 };
                 postMessage('点击提交按钮|' + JSON.stringify(data));
              }, 100);
            }
          }
        }
      }, true);

      // 3. 白鹭引擎 (Egret) Canvas 游戏虚拟点击捕获机制 (捕获阶段深度拦截)
      var lastCanvasRecordTime = 0;
      function tryRecordEgretCanvas(target, clientX, clientY) {
        if (!target) return false;
        var now = Date.now();
        if (now - lastCanvasRecordTime < 400) return true; // 400ms防抖去重

        try {
          function findEgretStage(obj, depth) {
            if (!obj || depth > 3) return null;
            if (obj.$hitTest || obj.hitTest) return obj;
            if (obj.stage && (obj.stage.$hitTest || obj.stage.hitTest)) return obj.stage;
            for (var k in obj) {
              try {
                if (k.startsWith('$') || k.indexOf('egret') !== -1 || k === 'player' || k === 'stage') {
                  var res = findEgretStage(obj[k], depth + 1);
                  if (res) return res;
                }
              } catch(_) {}
            }
            return null;
          }

          function getEgretContext(initialTarget) {
            var targetCanvas = initialTarget && initialTarget.tagName === 'CANVAS' ? initialTarget : null;
            var stage = targetCanvas ? findEgretStage(targetCanvas, 0) : null;

            if (!stage) {
              var canvases = Array.from(document.querySelectorAll('canvas'));
              for (var i = 0; i < canvases.length; i++) {
                stage = findEgretStage(canvases[i], 0);
                if (stage) { targetCanvas = canvases[i]; break; }
              }
            }

            if (!stage) {
              var player = document.querySelector('.egret-player, [data-entry-class]');
              if (player) {
                stage = findEgretStage(player, 0);
                if (stage) targetCanvas = player.querySelector('canvas') || document.querySelector('canvas');
              }
            }

            if (!stage && typeof window !== 'undefined') {
              if (window.stage) stage = findEgretStage(window.stage, 0);
              if (!stage && window.egret) {
                if (window.egret.MainContext && window.egret.MainContext.instance && window.egret.MainContext.instance.stage) {
                  stage = window.egret.MainContext.instance.stage;
                } else if (window.egret.lifecycle && window.egret.lifecycle.stage) {
                  stage = window.egret.lifecycle.stage;
                } else {
                  stage = findEgretStage(window.egret, 0);
                }
              }
              if (!stage && window.player) stage = findEgretStage(window.player, 0);
              if (stage && !targetCanvas) targetCanvas = document.querySelector('canvas');
            }

            if (!stage) {
              var iframes = Array.from(document.querySelectorAll('iframe'));
              for (var f = 0; f < iframes.length; f++) {
                try {
                  var idoc = iframes[f].contentDocument || (iframes[f].contentWindow && iframes[f].contentWindow.document);
                  var iwin = iframes[f].contentWindow;
                  if (idoc) {
                    var icanvases = Array.from(idoc.querySelectorAll('canvas'));
                    for (var c = 0; c < icanvases.length; c++) {
                      stage = findEgretStage(icanvases[c], 0);
                      if (stage) { targetCanvas = icanvases[c]; break; }
                    }
                    if (stage) break;
                  }
                } catch(_) {}
              }
            }

            return (stage && targetCanvas) ? { stage: stage, canvas: targetCanvas } : null;
          }

          var ctx = getEgretContext(target);
          if (!ctx) return false;

          var stage = ctx.stage;
          var canvas = ctx.canvas;
          var rect = canvas.getBoundingClientRect();

          // 核心换算：基于白鹭舞台逻辑分辨率精确折算物理触控点
          var stageW = (stage && stage.stageWidth) ? stage.stageWidth : (canvas.width || rect.width);
          var stageH = (stage && stage.stageHeight) ? stage.stageHeight : (canvas.height || rect.height);
          var scaleX = stageW / (rect.width || 1);
          var scaleY = stageH / (rect.height || 1);
          var stageX = (clientX - rect.left) * scaleX;
          var stageY = (clientY - rect.top) * scaleY;

          var egretItems = [];
          function traverse(node) {
            if (!node || node.visible === false) return;
            var rawText = node.text || (node.labelDisplay && node.labelDisplay.text) || node.label || node.title || node.prompt;
            if (typeof rawText === 'string') {
              var cleanText = rawText.trim();
              if (cleanText !== '') {
                var isClickable = Boolean(
                  node.touchEnabled ||
                  (node.$EventDispatcher && node.$EventDispatcher.$events && node.$EventDispatcher.$events['touchTap']) ||
                  (typeof node.hasEventListener === 'function' && node.hasEventListener('touchTap'))
                );

                var p = node.parent;
                var climb = 0;
                while (p && climb < 4) {
                  if (p.touchEnabled ||
                      (p.$EventDispatcher && p.$EventDispatcher.$events && p.$EventDispatcher.$events['touchTap']) ||
                      (typeof p.hasEventListener === 'function' && p.hasEventListener('touchTap'))) {
                    isClickable = true;
                    break;
                  }
                  p = p.parent;
                  climb++;
                }

                var gx = Math.round(node.x || 0);
                var gy = Math.round(node.y || 0);
                if (typeof node.localToGlobal === 'function') {
                  try {
                    var pt = node.localToGlobal(0, 0);
                    if (pt && typeof pt.x === 'number') {
                      gx = Math.round(pt.x);
                      gy = Math.round(pt.y);
                    }
                  } catch(_) {}
                }

                egretItems.push({
                  text: cleanText,
                  rawText: rawText,
                  target: node,
                  x: gx,
                  y: gy,
                  w: node.width || (p && p.width) || 60,
                  h: node.height || (p && p.height) || 30,
                  isClickable: isClickable
                });
              }
            }

            if (node.$children && node.$children.length > 0) {
              for (var i = 0; i < node.$children.length; i++) traverse(node.$children[i]);
            } else if (node.numChildren && node.getChildAt) {
              for (var i = 0; i < node.numChildren; i++) traverse(node.getChildAt(i));
            }
          }

          traverse(stage);

          var hitCandidate = null;
          var minDistance = 999999;

          for (var i = 0; i < egretItems.length; i++) {
            var item = egretItems[i];
            var padding = 20; // 宽裕容错区，确保点在按钮附近也能准确识别
            var inside = (stageX >= item.x - padding && stageX <= item.x + item.w + padding &&
                          stageY >= item.y - padding && stageY <= item.y + item.h + padding);
            var centerX = item.x + item.w / 2;
            var centerY = item.y + item.h / 2;
            var dist = Math.hypot(stageX - centerX, stageY - centerY);

            if (inside) {
              if (!hitCandidate || (item.isClickable && !hitCandidate.isClickable) || (dist < minDistance)) {
                hitCandidate = item;
                minDistance = dist;
              }
            } else if (!hitCandidate && dist < 65 && dist < minDistance) {
              hitCandidate = item;
              minDistance = dist;
            }
          }

          if (hitCandidate) {
            lastCanvasRecordTime = now;
            var candidateText = hitCandidate.text;

            // 录制成功视觉动效反馈
            try {
              var ring = document.createElement('div');
              ring.className = '_auok_tap_indicator';
              var ringW = Math.max(32, hitCandidate.w * (rect.width / stageW));
              var ringH = Math.max(22, hitCandidate.h * (rect.height / stageH));
              var ringLeft = rect.left + hitCandidate.x * (rect.width / stageW);
              var ringTop = rect.top + hitCandidate.y * (rect.height / stageH);
              ring.style.cssText = 'position:fixed;left:' + ringLeft + 'px;top:' + ringTop + 'px;width:' + ringW + 'px;height:' + ringH + 'px;border-radius:6px;box-shadow:0 0 0 3px #10b981, 0 0 16px rgba(16,185,129,0.7);background:rgba(16,185,129,0.25);pointer-events:none;z-index:2147483647;transition:all 0.28s ease-out;';
              document.documentElement.appendChild(ring);
              setTimeout(function() {
                ring.style.transform = 'scale(1.15)';
                ring.style.opacity = '0';
                setTimeout(function() { if (ring.parentNode) ring.parentNode.removeChild(ring); }, 300);
              }, 220);
            } catch(_) {}

            var sameTextItems = egretItems.filter(function(it) { return it.text === candidateText; });
            var itemIdx = sameTextItems.indexOf(hitCandidate);
            var idx = itemIdx !== -1 ? itemIdx + 1 : 1;
            var total = sameTextItems.length;

            postMessage('点击文字|' + JSON.stringify({
              text: candidateText,
              index: idx,
              total: total
            }));
            return true;
          }
        } catch(err) {
          console.warn('[Auok] Egret canvas recording error:', err);
        }
        return false;
      }

      // 4. 多重事件深度捕获 (针对白鹭移动端 touchstart 被 preventDefault 场景进行兜底拦截)
      function extractCanvasFromEvent(e) {
        if (e.target && e.target.tagName === 'CANVAS') return e.target;
        if (e.composedPath) {
          var path = e.composedPath();
          for (var i = 0; i < path.length; i++) {
            if (path[i] && path[i].tagName === 'CANVAS') return path[i];
          }
        }
        return null;
      }

      // 捕获阶段监听 touchstart / touchend (关键修复：移动端白鹭引擎调用了 preventDefault，click事件不会发生)
      document.addEventListener('touchend', function(e) {
        var touch = (e.changedTouches && e.changedTouches[0]) || (e.touches && e.touches[0]);
        if (!touch) return;
        var canvas = extractCanvasFromEvent(e);
        if (canvas) {
          tryRecordEgretCanvas(canvas, touch.clientX, touch.clientY);
        }
      }, true);

      document.addEventListener('touchstart', function(e) {
        var touch = (e.touches && e.touches[0]) || (e.changedTouches && e.changedTouches[0]);
        if (!touch) return;
        var canvas = extractCanvasFromEvent(e);
        if (canvas) {
          tryRecordEgretCanvas(canvas, touch.clientX, touch.clientY);
        }
      }, true);

      // 捕获 PointerUp
      document.addEventListener('pointerup', function(e) {
        var canvas = extractCanvasFromEvent(e);
        if (canvas) {
          tryRecordEgretCanvas(canvas, e.clientX, e.clientY);
        }
      }, true);

      // 5. Capture Clicks
      document.addEventListener('click', function(e) {
        // 过滤右侧侧边栏切换手柄区域 (防止手柄点击被网页穿透录制)
        var winW = window.innerWidth || (document.documentElement && document.documentElement.clientWidth) || 360;
        var winH = window.innerHeight || (document.documentElement && document.documentElement.clientHeight) || 640;
        if (e.clientX >= (winW - 26) && e.clientY >= (winH / 2 - 40) && e.clientY <= (winH / 2 + 40)) {
          return;
        }

        let target = e.target;
        
        // Handle text nodes
        if (target.nodeType === 3) {
          target = target.parentElement;
        }
        
        if (!target) return;

        // 优先拦截 Canvas 游戏虚拟点击
        var canvas = extractCanvasFromEvent(e);
        if (canvas) {
          if (tryRecordEgretCanvas(canvas, e.clientX, e.clientY)) {
            return;
          }
        }

        // Priority 1: Images
        if (target.tagName === 'IMG') {
          postMessage('点击图片|' + (target.src || ''));
          return;
        }

        // 元素可见性判定（与 ScriptExecutor._auokIsVisible 保持一致）
        function isElementVisible(el) {
          if (!el) return false;
          try {
            if (el.hidden === true || (el.getAttribute && el.getAttribute('hidden') !== null)) return false;
            if (el.getAttribute && el.getAttribute('aria-hidden') === 'true') return false;
            if (el.style && (el.style.display === 'none' || el.style.visibility === 'hidden')) return false;
            if (typeof window !== 'undefined' && typeof window.getComputedStyle === 'function') {
              var st = window.getComputedStyle(el);
              if (st && (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0')) return false;
            }
            if (typeof el.offsetWidth === 'number' && typeof el.offsetHeight === 'number') {
              if (el.offsetWidth === 0 && el.offsetHeight === 0) {
                if (typeof el.getClientRects === 'function' && el.getClientRects().length === 0) return false;
                if (typeof el.getClientRects !== 'function') return false;
              }
            }
          } catch (_) {}
          return true;
        }

        // 智能完全匹配与多重元素定位函数（算法与 ScriptExecutor 100% 对齐）
        function getExactMatchInfo(clickedElement, targetText) {
          var trimmedTarget = (targetText || '').trim();
          if (!trimmedTarget) return { index: 1, total: 1 };

          // 优先检索常见可交互与文本容器节点，与执行器 candidateSelectors 一致
          var candidateSelectors = 'a, button, input, [role="button"], [onclick], label, span, p, h1, h2, h3, h4, h5, h6, li, td, th, b, strong, em, div';
          var allElements = Array.from(document.querySelectorAll(candidateSelectors));

          // 严格完全匹配 (trim 后全等)
          var matchedElements = allElements.filter(function(el) {
            var text = (typeof el.innerText === 'string' && (el.innerText.length > 0 || !isElementVisible(el)))
              ? el.innerText
              : (el.innerText || el.textContent || el.value || '');
            return text.trim() === trimmedTarget;
          });

          if (matchedElements.length > 0) {
            var visibleMatched = matchedElements.filter(isElementVisible);
            if (visibleMatched.length > 0) {
              matchedElements = visibleMatched;
            }
          }

          // 高效剪枝：优先保留最深层叶子匹配节点（与 ScriptExecutor 剪枝算法 100% 对齐）
          if (matchedElements.length > 1) {
            var leafMatched = [];
            for (var i = 0; i < matchedElements.length; i++) {
              var el = matchedElements[i];
              var isContainerOfOther = false;
              for (var j = 0; j < matchedElements.length; j++) {
                if (i !== j && el.contains(matchedElements[j])) {
                  isContainerOfOther = true;
                  break;
                }
              }
              if (!isContainerOfOther) {
                leafMatched.push(el);
              }
            }
            if (leafMatched.length > 0) {
              matchedElements = leafMatched;
            }
          }

          var total = matchedElements.length;
          if (total === 0) return { index: 1, total: 1 };

          // 定位当前被点击元素在 matchedElements 中的位置（支持精确节点或父子包含）
          var index = matchedElements.findIndex(function(el) {
            return el === clickedElement || el.contains(clickedElement) || clickedElement.contains(el);
          });

          return {
            index: index !== -1 ? index + 1 : 1,
            total: total
          };
        }

        // Priority 2: 链接与按钮交互元素 (a, button, role=button, input[type=button/submit])
        var linkElement = target.closest('a');
        if (linkElement) {
          var linkText = (linkElement.innerText || linkElement.textContent || '').trim();
          if (linkText && linkText.length < 150) {
            var linkInfo = getExactMatchInfo(linkElement, linkText);
            postMessage('点击文字|' + JSON.stringify({
              text: linkText,
              index: linkInfo.index,
              total: linkInfo.total
            }));
            return;
          }
        }

        var btnElement = target.closest('button');
        if (btnElement) {
          // 若是表单内的提交按钮且表单含有可采集输入字段，交由 submit 事件统一录制为“输入框提交”，避免重复生成两条脚本
          var btnForm = btnElement.closest ? btnElement.closest('form') : null;
          var isBtnSubmit = btnElement.type === 'submit' || (btnElement.getAttribute && btnElement.getAttribute('type') === 'submit');
          if (btnForm && isBtnSubmit) {
            var collected = collectFormData(btnForm);
            if (Object.keys(collected).length > 0) {
              lastClickedSubmitBtn = btnElement;
              lastClickedSubmitBtnTime = Date.now();
              return;
            }
          }

          var btnText = (btnElement.innerText || btnElement.textContent || btnElement.value || '').trim();
          if (btnText && btnText.length < 150) {
            var btnInfo = getExactMatchInfo(btnElement, btnText);
            postMessage('点击文字|' + JSON.stringify({
              text: btnText,
              index: btnInfo.index,
              total: btnInfo.total
            }));
            return;
          }
        }

        var roleBtn = target.closest('[role="button"]');
        if (roleBtn) {
          var roleBtnText = (roleBtn.innerText || roleBtn.textContent || '').trim();
          if (roleBtnText && roleBtnText.length < 100) {
            var roleBtnInfo = getExactMatchInfo(roleBtn, roleBtnText);
            postMessage('点击文字|' + JSON.stringify({
              text: roleBtnText,
              index: roleBtnInfo.index,
              total: roleBtnInfo.total
            }));
            return;
          }
        }

        // input 按钮（type="button", "submit", "reset"）
        if (target.tagName === 'INPUT' && (target.type === 'button' || target.type === 'submit' || target.type === 'reset')) {
          if (target.type === 'submit') {
            var inputForm = target.closest ? target.closest('form') : null;
            if (inputForm && Object.keys(collectFormData(inputForm)).length > 0) {
              lastClickedSubmitBtn = target;
              lastClickedSubmitBtnTime = Date.now();
              return;
            }
          }
          var btnVal = (target.value || '').trim();
          if (btnVal && btnVal.length < 100) {
            var inputBtnInfo = getExactMatchInfo(target, btnVal);
            postMessage('点击文字|' + JSON.stringify({
              text: btnVal,
              index: inputBtnInfo.index,
              total: inputBtnInfo.total
            }));
            return;
          }
        }

        // 通用文本节点（span, p, div, label, li 等）
        if (target.tagName !== 'INPUT' && target.tagName !== 'TEXTAREA' && target.tagName !== 'SELECT') {
          var text = (target.innerText || target.textContent || '').trim();
          if (text.length > 0 && text.length < 100) {
            var genericInfo = getExactMatchInfo(target, text);
            postMessage('点击文字|' + JSON.stringify({
              text: text,
              index: genericInfo.index,
              total: genericInfo.total
            }));
            return;
          }
        }

        // 无文本纯背景图元素检测（仅识别真实 url(...) 背景图片，忽略 linear-gradient 等 CSS 渐变样式）
        try {
          var computedStyle = window.getComputedStyle(target);
          var bgImg = (computedStyle && computedStyle.backgroundImage) || 'none';
          if (bgImg !== 'none' && bgImg.indexOf('url(') !== -1) {
            var urlMatch = bgImg.match(/url\(["']?([^"')]+)["']?\)/);
            var bgUrl = urlMatch && urlMatch[1] ? urlMatch[1] : '';
            if (bgUrl) {
              postMessage('点击图片|' + bgUrl);
              return;
            }
          }
        } catch (e) {}

        // Priority 3: Non-text elements (SVG icons, Icon buttons, font icons)
        function getCssSelector(el) {
          if (el.id) return '#' + el.id;
          let path = [];
          let current = el;
          while (current && current.nodeType === 1 && current.tagName.toLowerCase() !== 'body' && current.tagName.toLowerCase() !== 'html') {
            let selector = current.tagName.toLowerCase();
            if (current.id) {
              selector += '#' + current.id;
              path.unshift(selector);
              break;
            } else if (current.className && typeof current.className === 'string') {
              let classes = current.className.trim().split(new RegExp('\\s+')).filter(c => c && !c.includes(':') && !c.startsWith('ng-'));
              if (classes.length > 0) {
                selector += '.' + classes.slice(0, 2).join('.');
              }
            }
            let parent = current.parentElement;
            if (parent) {
              let siblings = Array.from(parent.children).filter(child => child.tagName === current.tagName);
              if (siblings.length > 1) {
                let index = siblings.indexOf(current) + 1;
                selector += ':nth-of-type(' + index + ')';
              }
            }
            path.unshift(selector);
            current = parent;
            if (path.length >= 3) break;
          }
          return path.join(' > ');
        }

        // Priority 3: 仅针对真正无文本的可交互元素（如 SVG矢量图标、字体图标、纯图标按钮、或声明了 cursor: pointer 的交互组件）
        var clickableParent = target.closest('button, [role="button"], a, svg, i, [onclick]');
        if (!clickableParent) {
          try {
            var compStyle = window.getComputedStyle(target);
            if (compStyle.cursor === 'pointer' && target.tagName !== 'BODY' && target.tagName !== 'HTML') {
              clickableParent = target;
            }
          } catch (_) {}
        }

        // 核心过滤：若仅是普通网页空白区域（如无文字背景容器、body、html等），直接忽略不录制
        if (!clickableParent) {
          return;
        }

        if (clickableParent.tagName !== 'INPUT' && clickableParent.tagName !== 'TEXTAREA') {
          var selector = getCssSelector(clickableParent);
          if (selector) {
            var tagDesc = clickableParent.tagName.toLowerCase();
            postMessage('点击选择器|' + selector + '|' + tagDesc);
          }
        }
      }, true);
    })();
  ''';
}
