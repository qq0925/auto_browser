import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../models/browser_tab.dart';
import '../models/browser_data.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:path_provider/path_provider.dart';
import '../services/background_keep_alive_service.dart';
import '../utils/welcome_manager.dart';

class BrowserProvider extends ChangeNotifier {
  final List<BrowserTab> _tabs = [];
  int _currentIndex = 0;
  final List<Bookmark> _bookmarks = [];
  final List<HistoryItem> _history = [];
  bool _isDarkMode = false;
  bool _keepScreenOn = false;
  bool _backgroundKeepAlive = true; // 脚本运行期间默认开启切后台保活
  bool _autoLeaveMode = false;
  bool _isScriptPanelExpanded = false; // Default to false (collapsed)
  String _searchEngine = 'Baidu'; // Default to Baidu
  String? _nightCssContent;
  int _maxHistoryDays = 4; // 最大历史记录保存天数，默认4天，0为永久保存
  String _fontSize = '普通'; // 网页字体大小，默认普通 (100%)

  static const List<String> fontSizeOptions = ['最大', '较大', '普通', '较小', '最小'];
  static const Map<String, int> fontSizeZoomMap = {
    '最大': 130,
    '较大': 115,
    '普通': 100,
    '较小': 85,
    '最小': 75,
  };

  Timer? _saveBookmarksAndHistoryTimer;
  Timer? _saveTabsStateTimer;
  /// 独立进度通知器：仅驱动顶部 3px 进度条局部重绘，避免网页加载期间触发全页 Consumer 重建
  final ValueNotifier<double> currentProgressNotifier =
      ValueNotifier<double>(1.0);

  void _scheduleSaveBookmarksAndHistory() {
    _saveBookmarksAndHistoryTimer?.cancel();
    _saveBookmarksAndHistoryTimer = Timer(const Duration(milliseconds: 1200), () {
      _saveBookmarksAndHistoryTimer = null;
      _saveBookmarksAndHistory();
    });
  }

  void _scheduleSaveTabsState() {
    _saveTabsStateTimer?.cancel();
    _saveTabsStateTimer = Timer(const Duration(milliseconds: 1200), () {
      _saveTabsStateTimer = null;
      _saveTabsState();
    });
  }

  Future<void> _saveQueue = Future<void>.value();
  bool _isDisposed = false;

  void _safeNotifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _saveBookmarksAndHistoryTimer?.cancel();
    _saveTabsStateTimer?.cancel();
    for (final tab in _tabs) {
      tab.stopAutoRefresh();
      tab.cancelScheduleTask(resetConfig: false);
    }
    currentProgressNotifier.dispose();
    super.dispose();
  }

  // Hardcoded fallback CSS for Night Mode (High Specificity)
  static const String _fallbackNightCss = '''
    html, body {
      background-color: #121212 !important;
      color: #e0e0e0 !important;
    }
    div, p, span, a, li, ul, ol, table, tr, td, th, h1, h2, h3, h4, h5, h6 {
      background-color: transparent !important;
      color: inherit !important;
    }
    a { color: #bb86fc !important; }
    input, textarea, select, button {
      background-color: #333 !important;
      color: #fff !important;
      border-color: #555 !important;
    }
    img { opacity: 0.8 !important; }
  ''';

  // Need a navigator key to access context for AssetBundle if context not available
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  List<BrowserTab> get tabs => _tabs;
  int get currentIndex => _currentIndex;
  List<Bookmark> get bookmarks => _bookmarks;

  // Filter welcome pages from visible history
  List<HistoryItem> get history => _history
      .where((item) => !WelcomeManager.isWelcomeUrl(item.url))
      .toList();

  bool get isDarkMode => _isDarkMode;
  bool get keepScreenOn => _keepScreenOn;
  bool get backgroundKeepAlive => _backgroundKeepAlive;
  bool get autoLeaveMode => _autoLeaveMode;
  bool get isScriptPanelExpanded => _isScriptPanelExpanded;
  String get searchEngine => _searchEngine;
  String? get nightCssContent => _nightCssContent;
  int get maxHistoryDays => _maxHistoryDays;
  String get fontSize => _fontSize;
  int get textZoom => fontSizeZoomMap[_fontSize] ?? 100;

  BrowserTab? get currentTab =>
      _tabs.isNotEmpty && _currentIndex >= 0 && _currentIndex < _tabs.length
          ? _tabs[_currentIndex]
          : null;

  late final Future<void> _initFuture;

  BrowserProvider() {
    _initFuture = _init();
  }

  /// 供启动页与自动化测试显式等待异步初始化完成
  Future<void> ensureInitialized() => _initFuture;

  Future<void> _init() async {
    await _loadBookmarksAndHistory();
    // await _restoreTabsState(); // Removed restoration logic
    // Instead, just ensure settings are loaded or defaults set, and add a default tab
    await _loadSettings();
    await addTab(); // Always start with a new tab
    try {
      final String content = await rootBundle.loadString('assets/night.css');
      _nightCssContent = content;
      _nightModeUserScript = null; // Reset cache to use loaded content
    } catch (e) {
      debugPrint('Error loading night.css: $e');
    }

    // Apply restored dark mode to any existing tabs (handling race condition)
    if (_isDarkMode && _nightCssContent != null) {
      for (final tab in List<BrowserTab>.from(_tabs)) {
        if (tab.controller != null && nightModeUserScript != null) {
          tab.controller!.addUserScript(userScript: nightModeUserScript!);
          _injectNightMode(tab.controller!);
        }
      }
    }

    // Start background welcome.html update (fire-and-forget)
    WelcomeManager.updateWelcomeInBackground();

    _isInitialized = true;
    _safeNotifyListeners();
  }

  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;

  UserScript? _nightModeUserScript;

  String _getNightModeJs() {
    final css = (_nightCssContent != null && _nightCssContent!.isNotEmpty)
        ? _nightCssContent
        : _fallbackNightCss;

    // Escape newlines and quotes for JS string
    final safeCss = css!
        .replaceAll('\n', ' ')
        .replaceAll("'", "\\'")
        .replaceAll('"', '\\"');

    return '''
      (function() {
        // 1. Immediately hide page to prevent white flash
        if (!document.getElementById('auok-night-mode')) {
          var hideStyle = document.createElement('style');
          hideStyle.id = 'auok-night-hide';
          hideStyle.innerHTML = 'html, body { visibility: hidden !important; background: #121212 !important; }';
          var earlyTarget = document.head || document.documentElement || document.body;
          if (earlyTarget) earlyTarget.appendChild(hideStyle);
        }
        
        // 2. Inject night mode CSS
        if (document.getElementById('auok-night-mode')) {
          document.getElementById('auok-night-hide')?.remove();
          return;
        }
        var style = document.createElement('style');
        style.id = 'auok-night-mode';
        style.innerHTML = '$safeCss';
        var target = document.head || document.documentElement;
        if (target) {
          target.appendChild(style);
        } else {
          setTimeout(function() {
             var targetRetry = document.head || document.documentElement;
             if (targetRetry) targetRetry.appendChild(style);
          }, 50);
        }
        
        // 3. Reveal page after CSS is applied
        requestAnimationFrame(function() {
          document.getElementById('auok-night-hide')?.remove();
        });
      })();
    ''';
  }

  UserScript? get nightModeUserScript {
    // if (_nightCssContent == null) return null; // Removed to allow fallback
    _nightModeUserScript ??= UserScript(
      source: _getNightModeJs(),
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    );
    return _nightModeUserScript;
  }

  void toggleDarkMode(bool value) {
    _isDarkMode = value;
    _safeNotifyListeners();
    _saveTabsState();

    // 统一同步所有标签页的夜间模式（不覆盖各标签独立 UA 视图模式），关闭时彻底清除注入样式
    for (final tab in List<BrowserTab>.from(_tabs)) {
      final ctrl = tab.controller;
      if (ctrl == null) continue;
      try {
        ctrl.setSettings(
          settings: InAppWebViewSettings(
            preferredContentMode: getPreferredContentModeForTab(tab),
            forceDark: value ? ForceDark.ON : ForceDark.OFF,
            algorithmicDarkeningAllowed: value,
          ),
        );
      } catch (_) {}

      if (value) {
        if (nightModeUserScript != null) {
          ctrl.addUserScript(userScript: nightModeUserScript!);
          _injectNightMode(ctrl);
        }
      } else {
        if (nightModeUserScript != null) {
          ctrl.removeUserScript(userScript: nightModeUserScript!);
        }
        ctrl.evaluateJavascript(source: '''
          (function() {
            try {
              var s = document.getElementById('auok-night-mode');
              if (s && s.parentNode) s.parentNode.removeChild(s);
              var h = document.getElementById('auok-night-hide');
              if (h && h.parentNode) h.parentNode.removeChild(h);
              if (document.body) document.body.style.backgroundColor = '';
              if (document.documentElement) document.documentElement.style.backgroundColor = '';
            } catch(e) {}
          })();
        ''');
      }
    }
  }

  void injectNightMode(InAppWebViewController controller) {
    final css = (_nightCssContent != null && _nightCssContent!.isNotEmpty)
        ? _nightCssContent
        : _fallbackNightCss;

    if (css != null) {
      try {
        if (Platform.isWindows) {
          // 注入可移除的 #auok-night-mode 样式节点，便于关闭夜间模式时完整还原
          controller.evaluateJavascript(source: _getNightModeJs());
          controller.evaluateJavascript(source: """
            (function() {
              try {
                if (document.body) document.body.style.backgroundColor = '#121212';
                if (document.documentElement) document.documentElement.style.backgroundColor = '#121212';
              } catch(e) {}
            })();
          """);
        } else {
          // Mobile (Android/iOS): Use original, standard method
          controller.evaluateJavascript(source: _getNightModeJs());
        }
      } catch (_) {}
    }
  }

  void _injectNightMode(InAppWebViewController controller) {
    injectNightMode(controller);
  }

  void toggleKeepScreenOn(bool value) {
    _keepScreenOn = value;
    if (value) {
      WakelockPlus.enable();
    } else {
      WakelockPlus.disable();
    }
    notifyListeners();
    _saveTabsState();
  }

  /// 开关「后台运行保活」（Android 启停前台常驻通知，iOS 启用切后台短时缓冲）
  void toggleBackgroundKeepAlive(bool value) {
    _backgroundKeepAlive = value;
    unawaited(BackgroundKeepAliveService.setEnabled(value));
    _safeNotifyListeners();
    _saveTabsState();
  }

  void toggleAutoLeaveMode(bool value) {
    _autoLeaveMode = value;
    notifyListeners();
    _saveTabsState();
  }

  bool _isAdBlockEnabled = true;
  bool get isAdBlockEnabled => _isAdBlockEnabled;

  void toggleAdBlock(bool value) {
    _isAdBlockEnabled = value;
    notifyListeners();
    _saveTabsState();
  }

  bool _isNoImageMode = false;
  bool get isNoImageMode => _isNoImageMode;

  bool _isGlobalMuted = false;
  bool get isGlobalMuted => _isGlobalMuted;

  /// 判断指定标签页当前是否处于静音状态（优先读取单标签覆盖，null 时继承全局静音）
  bool isMutedForTab(BrowserTab? tab) {
    if (tab != null && tab.isMuted != null) {
      return tab.isMuted!;
    }
    return _isGlobalMuted;
  }

  UserScript? _muteUserScript;

  /// 媒体静音核心 JS：拦截当前及动态新增的 video/audio 并可恢复原音量
  static String buildMuteModeJs({bool muted = true}) {
    if (!muted) {
      return '''
        (function() {
          try {
            window.__auokTabMuted = false;
            if (window.__auokMuteObserver) {
              window.__auokMuteObserver.disconnect();
              window.__auokMuteObserver = null;
            }
            var media = document.querySelectorAll('video, audio');
            for (var i = 0; i < media.length; i++) {
              var m = media[i];
              if (m.hasAttribute('data-auok-orig-muted')) {
                m.muted = m.getAttribute('data-auok-orig-muted') === 'true';
                m.removeAttribute('data-auok-orig-muted');
              } else {
                m.muted = false;
              }
            }
          } catch (_) {}
        })();
      ''';
    }
    return '''
      (function() {
        try {
          window.__auokTabMuted = true;
          var applyMute = function(el) {
            if (!el || (el.tagName !== 'VIDEO' && el.tagName !== 'AUDIO')) return;
            if (!el.hasAttribute('data-auok-orig-muted')) {
              el.setAttribute('data-auok-orig-muted', el.muted ? 'true' : 'false');
            }
            el.muted = true;
          };
          var media = document.querySelectorAll('video, audio');
          for (var i = 0; i < media.length; i++) applyMute(media[i]);

          if (!window.__auokMuteHooked && typeof HTMLMediaElement !== 'undefined') {
            window.__auokMuteHooked = true;
            var origPlay = HTMLMediaElement.prototype.play;
            HTMLMediaElement.prototype.play = function() {
              if (window.__auokTabMuted) {
                try { applyMute(this); } catch (_) {}
              }
              return origPlay.apply(this, arguments);
            };
          }

          if (!window.__auokMuteObserver) {
            var install = function() {
              var root = document.documentElement || document;
              if (!root) return false;
              var obs = new MutationObserver(function(mutations) {
                if (!window.__auokTabMuted) return;
                for (var i = 0; i < mutations.length; i++) {
                  var added = mutations[i].addedNodes;
                  if (!added) continue;
                  for (var j = 0; j < added.length; j++) {
                    var node = added[j];
                    if (node.nodeType !== 1) continue;
                    if (node.tagName === 'VIDEO' || node.tagName === 'AUDIO') {
                      applyMute(node);
                    } else if (node.querySelectorAll) {
                      var nested = node.querySelectorAll('video, audio');
                      for (var k = 0; k < nested.length; k++) applyMute(nested[k]);
                    }
                  }
                }
              });
              obs.observe(root, { childList: true, subtree: true });
              window.__auokMuteObserver = obs;
              return true;
            };
            if (!install()) {
              document.addEventListener('DOMContentLoaded', install, { once: true });
            }
          }
        } catch (_) {}
      })();
    ''';
  }

  UserScript get muteUserScript {
    _muteUserScript ??= UserScript(
      source: buildMuteModeJs(muted: true),
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    );
    return _muteUserScript!;
  }

  /// 在当前页面执行一次幂等静音注入（供 onLoadStop 兜底）
  Future<void> injectMuteMode(InAppWebViewController controller) async {
    try {
      await controller.evaluateJavascript(source: buildMuteModeJs(muted: true));
    } catch (_) {}
  }

  /// 为指定控制器开启或关闭静音（同步增删 UserScript 并即时作用于页面媒体）
  Future<void> applyMuteModeToController(
      InAppWebViewController controller, bool muted) async {
    if (muted) {
      try {
        await controller.removeUserScript(userScript: muteUserScript);
      } catch (_) {}
      try {
        await controller.addUserScript(userScript: muteUserScript);
      } catch (_) {}
      await injectMuteMode(controller);
    } else {
      try {
        await controller.removeUserScript(userScript: muteUserScript);
      } catch (_) {}
      try {
        await controller.evaluateJavascript(
            source: buildMuteModeJs(muted: false));
      } catch (_) {}
    }
  }

  /// 全局一键静音开关（同步作用于所有未单独覆盖静音设置的标签页）
  Future<void> toggleGlobalMute(bool value) async {
    _isGlobalMuted = value;
    _safeNotifyListeners();
    _saveTabsState();
    for (final tab in List<BrowserTab>.from(_tabs)) {
      if (tab.controller != null && tab.isMuted == null) {
        await applyMuteModeToController(tab.controller!, value);
      }
    }
  }

  /// 快速切换指定标签页的独立静音状态
  Future<void> toggleTabMute(BrowserTab tab) async {
    final targetMuted = !isMutedForTab(tab);
    tab.isMuted = (targetMuted == _isGlobalMuted) ? null : targetMuted;
    if (tab.controller != null) {
      await applyMuteModeToController(tab.controller!, targetMuted);
    }
    _safeNotifyListeners();
    _saveTabsState();
  }

  /// 判断指定标签页当前是否处于无图模式（优先读取单标签覆盖，null 时继承全局开关）
  bool isNoImageForTab(BrowserTab? tab) {
    if (tab != null && tab.noImageMode != null) {
      return tab.noImageMode!;
    }
    return _isNoImageMode;
  }

  UserScript? _noImageUserScript;

  /// 无图模式核心 JS：在文档解析前注入 0ms 透明占位 CSS 阻断视觉闪现，并监听移除外部图片请求
  static String buildNoImageModeJs({bool? isWindowsOverride}) {
    final enableAttrStrip = isWindowsOverride ?? Platform.isWindows;
    return '''
      (function() {
        try {
          var href = window.location.href || '';
          if (href.indexOf('welcome.html') !== -1 || href.indexOf('welcome_2.html') !== -1 || href.indexOf('test.txsj.ink') !== -1 || href.indexOf('about:blank') !== -1 || href.indexOf('about:srcdoc') !== -1) {
            return;
          }
          var styleId = '_auok_no_image_style';
          var cssText =
            'img:not([data-auok-allow]) { content: url("data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7") !important; } ' +
            'svg image, picture > source { display: none !important; } ' +
            '* { background-image: none !important; }';

          var ensureStyle = function() {
            if (document.getElementById(styleId)) return true;
            var target = document.head || document.documentElement;
            if (!target) return false;
            var style = document.createElement('style');
            style.id = styleId;
            style.textContent = cssText;
            target.appendChild(style);
            return true;
          };

          if (!ensureStyle()) {
            var styleObserver = new MutationObserver(function() {
              if (ensureStyle()) {
                styleObserver.disconnect();
              }
            });
            styleObserver.observe(document, { childList: true, subtree: true });
          }

          var stripImg = function(img) {
            if (!img || img.tagName !== 'IMG') return;
            if (img.hasAttribute('srcset')) img.removeAttribute('srcset');
            var curSrc = img.getAttribute('src');
            if (curSrc && curSrc.indexOf('data:') !== 0) {
              img.setAttribute('data-auok-noimg-src', curSrc);
              img.removeAttribute('src');
            }
          };

          var existingImgs = document.querySelectorAll('img');
          for (var i = 0; i < existingImgs.length; i++) {
            stripImg(existingImgs[i]);
          }

          if (${enableAttrStrip ? 'true' : 'false'} && !window.__auokNoImgObserverInstalled) {
            window.__auokNoImgObserverInstalled = true;
            var installObserver = function() {
              var root = document.documentElement || document;
              if (!root) return false;
              var observer = new MutationObserver(function(mutations) {
                for (var mIdx = 0; mIdx < mutations.length; mIdx++) {
                  var m = mutations[mIdx];
                  if (m.type === 'attributes' && m.target) {
                    stripImg(m.target);
                  } else if (m.addedNodes) {
                    for (var j = 0; j < m.addedNodes.length; j++) {
                      var node = m.addedNodes[j];
                      if (node.nodeType === 1) {
                        if (node.tagName === 'IMG') {
                          stripImg(node);
                        } else if (node.querySelectorAll) {
                          var imgs = node.querySelectorAll('img');
                          for (var k = 0; k < imgs.length; k++) stripImg(imgs[k]);
                        }
                      }
                    }
                  }
                }
              });
              observer.observe(root, {
                childList: true,
                subtree: true,
                attributes: true,
                attributeFilter: ['src', 'srcset']
              });
              window.__auokNoImgObserver = observer;
              return true;
            };
            if (!installObserver()) {
              document.addEventListener('DOMContentLoaded', installObserver, { once: true });
            }
          }
        } catch(e) {}
      })();
    ''';
  }

  /// 获取文档开始解析即生效的无图模式 UserScript
  UserScript get noImageUserScript {
    _noImageUserScript ??= UserScript(
      source: buildNoImageModeJs(),
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    );
    return _noImageUserScript!;
  }

  /// 在当前页面执行一次幂等无图清理（供 onLoadStop 兜底调用）
  Future<void> injectNoImageMode(InAppWebViewController controller) async {
    try {
      await controller.evaluateJavascript(source: buildNoImageModeJs());
    } catch (_) {}
  }

  /// 构建或应用无图模式到指定 WebView 控制器（含设置同步、UserScript 增删及当前页即时生效）
  Future<void> applyNoImageModeToController(
      InAppWebViewController controller, bool enabled) async {
    try {
      await controller.setSettings(
        settings: InAppWebViewSettings(
          blockNetworkImage: enabled,
          loadsImagesAutomatically: !enabled,
        ),
      );
    } catch (_) {}

    if (enabled) {
      try {
        await controller.removeUserScript(userScript: noImageUserScript);
      } catch (_) {}
      try {
        await controller.addUserScript(userScript: noImageUserScript);
      } catch (_) {}
      await injectNoImageMode(controller);
    } else {
      try {
        await controller.removeUserScript(userScript: noImageUserScript);
      } catch (_) {}
      try {
        await controller.evaluateJavascript(source: '''
          (function() {
            try {
              if (window.__auokNoImgObserver) {
                window.__auokNoImgObserver.disconnect();
                window.__auokNoImgObserver = null;
              }
              window.__auokNoImgObserverInstalled = false;
              var style = document.getElementById('_auok_no_image_style');
              if (style && style.parentNode) {
                style.parentNode.removeChild(style);
              }
              var imgs = document.querySelectorAll('img[data-auok-noimg-src]');
              for (var i = 0; i < imgs.length; i++) {
                var orig = imgs[i].getAttribute('data-auok-noimg-src');
                if (orig) {
                  imgs[i].setAttribute('src', orig);
                  imgs[i].removeAttribute('data-auok-noimg-src');
                }
              }
            } catch(e) {}
          })();
        ''');
      } catch (_) {}
    }
  }

  /// 切换全局无图模式，并立即同步到所有已打开且未单独覆盖的标签页
  void toggleNoImageMode(bool value) async {
    _isNoImageMode = value;
    _safeNotifyListeners();
    _saveTabsState();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('browser_no_image_mode', value);
    } catch (_) {}

    for (final tab in List<BrowserTab>.from(_tabs)) {
      if (tab.controller != null && tab.noImageMode == null) {
        try {
          await applyNoImageModeToController(tab.controller!, value);
        } catch (_) {}
      }
    }
  }

  // 已移除调试模式开关（_isDebugModeEnabled / toggleDebugMode）

  /// 设置网页字体大小并立即应用到所有打开的标签页
  void setFontSize(String size) async {
    if (fontSizeZoomMap.containsKey(size)) {
      _fontSize = size;
      _safeNotifyListeners();
      _saveTabsState();
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('browser_font_size', size);
      } catch (_) {}

      for (final tab in List<BrowserTab>.from(_tabs)) {
        if (tab.controller != null) {
          try {
            await tab.controller!.setSettings(
              settings: InAppWebViewSettings(textZoom: textZoom),
            );
            applyFontSizeToController(tab.controller!);
          } catch (_) {}
        }
      }
    }
  }

  /// 将当前字体大小与缩放规则应用到指定的 WebView 页面
  void applyFontSizeToController(InAppWebViewController controller) {
    final zoom = textZoom;
    final ratio = (zoom / 100.0).toStringAsFixed(2);
    // 跨平台全适应缩放：
    // 在 Chromium (Windows WebView2 / Android WebView) 和 WebKit (iOS) 中：
    // CSS zoom 和 -webkit-text-size-adjust 配合工作，保证文字、输入框、布局元素成比例完美缩放
    controller.evaluateJavascript(source: '''
      (function() {
        try {
          var s = document.getElementById('auok-font-size-adjust');
          if (!s) {
            s = document.createElement('style');
            s.id = 'auok-font-size-adjust';
            (document.head || document.documentElement).appendChild(s);
          }
          if ($zoom === 100) {
            s.textContent = '';
            if (document.body) {
              document.body.style.zoom = '';
            }
          } else {
            s.textContent = 'body { zoom: $ratio !important; -webkit-text-size-adjust: $zoom% !important; text-size-adjust: $zoom% !important; }';
            if (document.body) {
              document.body.style.zoom = '$ratio';
            }
          }
        } catch(e) {}
      })();
    ''');
  }

  static int _tabIdCounter = 0;

  static String normalizeUrl(String input) {
    var url = input.trim();
    if (url.isEmpty) return 'about:blank';
    final lower = url.toLowerCase();
    if (lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('file://') ||
        lower.startsWith('about:') ||
        lower.startsWith('javascript:') ||
        lower.startsWith('data:') ||
        lower.startsWith('blob:')) {
      return url;
    }
    return 'http://$url';
  }

  Future<void> addTab({
    String initialUrl = 'about:blank',
    String? initialTitle,
    String? customName,
    String? customUserAgent,
    bool switchToNewTab = true,
  }) async {
    _tabIdCounter++;
    final uniqueId = '${DateTime.now().millisecondsSinceEpoch}_$_tabIdCounter';
    final normalizedUrl = normalizeUrl(initialUrl);

    final tab = BrowserTab(
      id: uniqueId,
      url: normalizedUrl,
      title: initialTitle ??
          (normalizedUrl == 'about:blank' ? '新标签页' : '正在加载...'),
      customName: customName,
      customUserAgent: customUserAgent,
    );
    _tabs.add(tab);
    if (switchToNewTab) {
      _currentIndex = _tabs.length - 1;
      currentProgressNotifier.value = tab.progress;
      applyProxyForTab(tab);
    }
    _safeNotifyListeners();
    _saveTabsState();
  }

  bool canCloseTab(int index) {
    if (index >= 0 && index < _tabs.length) {
      return !_tabs[index].isExecutingScript;
    }
    return false;
  }

  void removeTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];

    // Prevent closing if executing script
    if (tab.isExecutingScript) {
      return; // Caller should show error message
    }

    // 阻止后台自动刷新和定时计划任务继续运行
    tab.stopAutoRefresh();
    tab.cancelScheduleTask(resetConfig: false);

    _tabs.removeAt(index);

    if (_tabs.isEmpty) {
      _currentIndex = 0;
    } else if (_currentIndex >= _tabs.length) {
      _currentIndex = _tabs.length - 1;
    } else if (_currentIndex > index) {
      _currentIndex--;
    }

    if (currentTab != null) {
      applyProxyForTab(currentTab!);
    }
    currentProgressNotifier.value = currentTab?.progress ?? 1.0;
    _safeNotifyListeners();
    _saveTabsState();
  }

  void updateTabInfo(int index, String url, String title) {
    if (index >= 0 && index < _tabs.length) {
      final tab = _tabs[index];
      if (tab.url == url && tab.title == title) return;
      tab.url = url;
      tab.title = title;
      notifyListeners();
      _scheduleSaveTabsState();
    }
  }

  /// 应用指定标签页的代理规则（Android 通过 WebView ProxyController 进程级接管）
  Future<void> applyProxyForTab(BrowserTab tab) async {
    if (!Platform.isAndroid) return;
    try {
      final supported =
          await WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE);
      if (!supported) return;
      final proxyAddr = tab.resolvedProxyAddress;
      if (proxyAddr != null && proxyAddr.isNotEmpty) {
        final cleanAddr =
            proxyAddr.replaceFirst(RegExp(r'^https?://', caseSensitive: false), '');
        await ProxyController.instance().setProxyOverride(
          settings: ProxySettings(
            proxyRules: [ProxyRule(url: 'http://$cleanAddr')],
          ),
        );
      } else {
        await ProxyController.instance().clearProxyOverride();
      }
    } catch (e) {
      debugPrint('applyProxyForTab error: $e');
    }
  }

  /// 更新单个标签窗口的自定义设置（窗口名称、UA、代理信息、无图模式、静音、定时计划任务）
  Future<void> updateTabCustomSettings(
    int index,
    String? customName,
    String? customUserAgent, {
    String? proxyMode,
    String? proxyHost,
    String? proxyPort,
    String? proxyUsername,
    String? proxyPassword,
    bool? noImageMode,
    bool updateNoImageMode = false,
    bool? isMuted,
    bool updateMuteMode = false,
    String? scheduleMode,
    String? scheduleTimeText,
    int? scheduleDelayMinutes,
    bool? scheduleRefreshBeforeRun,
    bool updateSchedule = false,
    void Function(BrowserTab tab)? onScheduleTrigger,
    bool reloadIfNeeded = false,
  }) async {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];
    final normalizedName = customName?.trim();
    tab.customName =
        (normalizedName != null && normalizedName.isNotEmpty)
            ? normalizedName
            : null;

    final normalizedUa = customUserAgent?.trim();
    tab.customUserAgent =
        (normalizedUa != null && normalizedUa.isNotEmpty) ? normalizedUa : null;

    if (updateNoImageMode) {
      tab.noImageMode = noImageMode;
    }
    if (updateMuteMode) {
      tab.isMuted = isMuted;
    }
    if (updateSchedule) {
      if (scheduleMode != null) tab.scheduleMode = scheduleMode;
      if (scheduleTimeText != null) tab.scheduleTimeText = scheduleTimeText;
      if (scheduleDelayMinutes != null) {
        tab.scheduleDelayMinutes = scheduleDelayMinutes;
      }
      if (scheduleRefreshBeforeRun != null) {
        tab.scheduleRefreshBeforeRun = scheduleRefreshBeforeRun;
      }
      if (tab.scheduleMode == '关闭') {
        tab.cancelScheduleTask(resetConfig: true);
      } else if (onScheduleTrigger != null) {
        tab.startScheduleTask(onScheduleTrigger);
      }
    }

    final prevProxySignature = tab.proxySignature;
    if (proxyMode != null) tab.proxyMode = proxyMode;
    if (proxyHost != null) tab.proxyHost = proxyHost.trim();
    if (proxyPort != null) tab.proxyPort = proxyPort.trim();
    if (proxyUsername != null) tab.proxyUsername = proxyUsername.trim();
    if (proxyPassword != null) tab.proxyPassword = proxyPassword;
    final proxyChanged = tab.proxySignature != prevProxySignature;

    if (index == _currentIndex) {
      await applyProxyForTab(tab);
    }

    final effectiveNoImage = isNoImageForTab(tab);
    final effectiveMuted = isMutedForTab(tab);
    if (tab.controller != null) {
      try {
        await tab.controller!.setSettings(
          settings: InAppWebViewSettings(
            userAgent: getUserAgentString(tab.customUserAgent),
            preferredContentMode: getPreferredContentModeForTab(tab),
            supportMultipleWindows: false,
            blockNetworkImage: effectiveNoImage,
            loadsImagesAutomatically: !effectiveNoImage,
          ),
        );
        await applyNoImageModeToController(tab.controller!, effectiveNoImage);
        await applyMuteModeToController(tab.controller!, effectiveMuted);
        // Windows 切换代理会通过 BrowserView 重建 WebView2 环境，无需在旧控制器上重复 reload
        if (reloadIfNeeded && (!Platform.isWindows || !proxyChanged)) {
          await tab.controller!.reload();
        }
      } catch (_) {}
    }

    notifyListeners();
    _saveTabsState();
  }

  /// 通知浏览器层与定时/UI状态刷新（当定时触发或页面日志更新时调用）
  void notifyUiChanged() {
    _safeNotifyListeners();
  }

  void updateTabNavigationState(int index, bool canGoBack, bool canGoForward) {
    if (index >= 0 && index < _tabs.length) {
      final tab = _tabs[index];
      if (tab.canGoBack == canGoBack && tab.canGoForward == canGoForward) return;
      tab.canGoBack = canGoBack;
      tab.canGoForward = canGoForward;
      notifyListeners();
    }
  }

  void updateTabProgress(double progress) {
    if (_currentIndex >= 0 && _currentIndex < _tabs.length) {
      final tab = _tabs[_currentIndex];
      if ((tab.progress - progress).abs() < 0.01 &&
          progress != 0.0 &&
          progress != 1.0) {
        return;
      }
      tab.progress = progress;
      currentProgressNotifier.value = progress;
    }
  }

  void setCurrentIndex(int index) {
    if (index >= 0 && index < _tabs.length) {
      _currentIndex = index;
      currentProgressNotifier.value = _tabs[index].progress;
      applyProxyForTab(_tabs[index]);
      notifyListeners();
      _saveTabsState();
    }
  }

  void addToHistory(String url, String title) {
    if (url.startsWith('file:///') ||
        url == 'about:blank' ||
        WelcomeManager.isWelcomeUrl(url)) {
      return;
    }

    _history.insert(
        0,
        HistoryItem(
          title: title,
          url: url,
          visitedAt: DateTime.now(),
        ));
    _cleanExpiredHistory();
    notifyListeners();
    _scheduleSaveBookmarksAndHistory();
  }

  void updateHistoryTitle(String url, String title) {
    if (_history.isEmpty) return;

    // Check if the most recent item matches the URL
    if (_history.first.url == url) {
      final oldItem = _history.first;
      if (oldItem.title == title) return;
      _history[0] = HistoryItem(
        title: title,
        url: oldItem.url,
        visitedAt: oldItem.visitedAt,
      );
      notifyListeners();
      _scheduleSaveBookmarksAndHistory();
    }
  }

  void addBookmark(String url, String title) {
    _bookmarks.add(Bookmark(
      title: title,
      url: url,
      createdAt: DateTime.now(),
    ));
    notifyListeners();
    _saveBookmarksAndHistory();
  }

  /// 编辑并更新指定书签的名称与链接地址
  void updateBookmark(Bookmark oldBookmark, String newTitle, String newUrl) {
    final index = _bookmarks.indexOf(oldBookmark);
    if (index != -1) {
      _bookmarks[index] = Bookmark(
        title: newTitle.trim(),
        url: newUrl.trim(),
        createdAt: oldBookmark.createdAt,
      );
      notifyListeners();
      _saveBookmarksAndHistory();
    }
  }

  void removeBookmark(Bookmark bookmark) {
    _bookmarks.remove(bookmark);
    notifyListeners();
    _saveBookmarksAndHistory();
  }

  void removeBookmarkByUrl(String url) {
    _bookmarks.removeWhere((bookmark) => bookmark.url == url);
    notifyListeners();
    _saveBookmarksAndHistory();
  }

  bool isBookmarked(String url) {
    return _bookmarks.any((bookmark) => bookmark.url == url);
  }

  void toggleBookmark(String url, String title) {
    if (isBookmarked(url)) {
      removeBookmarkByUrl(url);
    } else {
      addBookmark(url, title);
    }
  }

  void sortBookmarks(String type) {
    if (type == 'url') {
      _bookmarks.sort((a, b) => a.url.compareTo(b.url));
    } else if (type == 'name') {
      _bookmarks.sort((a, b) => a.title.compareTo(b.title));
    } else if (type == 'time') {
      _bookmarks
          .sort((a, b) => b.createdAt.compareTo(a.createdAt)); // Newest first
    }
    notifyListeners();
    _saveBookmarksAndHistory();
  }

  void toggleScriptPanel() {
    _isScriptPanelExpanded = !_isScriptPanelExpanded;
    notifyListeners();
    _saveTabsState();
  }

  /// 明确展开脚本管理器抽屉
  void openScriptPanel() {
    if (!_isScriptPanelExpanded) {
      _isScriptPanelExpanded = true;
      notifyListeners();
      _saveTabsState();
    }
  }

  /// 明确收起/收纳脚本管理器抽屉
  void closeScriptPanel() {
    if (_isScriptPanelExpanded) {
      _isScriptPanelExpanded = false;
      notifyListeners();
      _saveTabsState();
    }
  }

  void removeHistory(HistoryItem item) {
    _history.remove(item);
    notifyListeners();
    _saveBookmarksAndHistory();
  }

  void clearHistory() {
    _history.clear();
    notifyListeners();
    _saveBookmarksAndHistory();
  }

  void clearBookmarks() {
    _bookmarks.clear();
    notifyListeners();
    _saveBookmarksAndHistory();
  }

  Future<void> _loadBookmarksAndHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _maxHistoryDays = prefs.getInt('max_history_days') ?? 4;
      final bookmarksJson = prefs.getStringList('bookmarks') ?? [];
      final historyJson = prefs.getStringList('history') ?? [];

      _bookmarks.clear();
      for (final json in bookmarksJson) {
        try {
          final data = jsonDecode(json);
          if (data is Map) {
            _bookmarks.add(Bookmark(
              title: data['title']?.toString() ?? '',
              url: data['url']?.toString() ?? '',
              createdAt: DateTime.tryParse(data['createdAt']?.toString() ?? '') ??
                  DateTime.now(),
            ));
          }
        } catch (e) {
          debugPrint('Skip malformed bookmark entry: $e');
        }
      }

      _history.clear();
      for (final json in historyJson) {
        try {
          final data = jsonDecode(json);
          if (data is Map) {
            final itemUrl = data['url']?.toString() ?? '';
            if (itemUrl.isEmpty ||
                itemUrl == 'about:blank' ||
                itemUrl.startsWith('file:///') ||
                WelcomeManager.isWelcomeUrl(itemUrl)) {
              continue;
            }
            _history.add(HistoryItem(
              title: data['title']?.toString() ?? '',
              url: itemUrl,
              visitedAt: DateTime.tryParse(data['visitedAt']?.toString() ?? '') ??
                  DateTime.now(),
            ));
          }
        } catch (e) {
          debugPrint('Skip malformed history entry: $e');
        }
      }
      _cleanExpiredHistory();
      _safeNotifyListeners();
    } catch (e) {
      debugPrint('Load bookmarks and history error: $e');
    }
  }

  /// 依据设置的最大保存天数清理过期历史记录（0 表示永久保存）
  void _cleanExpiredHistory() {
    if (_maxHistoryDays <= 0) return;
    final now = DateTime.now();
    _history.removeWhere((item) {
      final diffDays = now.difference(item.visitedAt).inDays;
      return diffDays >= _maxHistoryDays;
    });
  }

  /// 设置最大历史记录保存天数并持久化
  Future<void> setMaxHistoryDays(int days) async {
    _maxHistoryDays = days;
    _cleanExpiredHistory();
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('max_history_days', days);
      await _saveBookmarksAndHistory();
    } catch (e) {
      debugPrint('Save max history days error: $e');
    }
  }

  Future<void> _saveBookmarksAndHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
          'bookmarks',
          _bookmarks
              .map((bookmark) => jsonEncode({
                    'title': bookmark.title,
                    'url': bookmark.url,
                    'createdAt': bookmark.createdAt.toIso8601String(),
                  }))
              .toList());

      await prefs.setStringList(
          'history',
          _history
              .map((item) => jsonEncode({
                    'title': item.title,
                    'url': item.url,
                    'visitedAt': item.visitedAt.toIso8601String(),
                  }))
              .toList());
    } catch (e) {
      debugPrint('Save bookmarks and history error: $e');
    }
  }

  Future<void> _saveTabsState() {
    _saveQueue = _saveQueue.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();

        final tabsData = _tabs.map((tab) {
          String url = tab.url;
          if (url.startsWith('file:///')) {
            url = 'about:blank';
          }

          return {
            'url': url,
            'title': tab.title,
            'scriptFilePath': tab.scriptFilePath,
            'customName': tab.customName,
            'customUserAgent': tab.customUserAgent,
            'proxyMode': tab.proxyMode,
            'proxyHost': tab.proxyHost,
            'proxyPort': tab.proxyPort,
            'proxyUsername': tab.proxyUsername,
            'proxyPassword': tab.proxyPassword,
            'noImageMode': tab.noImageMode,
            'isMuted': tab.isMuted,
          };
        }).toList();

        final dataToSave = {
          'tabs': tabsData,
          'currentIndex': _currentIndex,
          'isDarkMode': _isDarkMode,
          'keepScreenOn': _keepScreenOn,
          'backgroundKeepAlive': _backgroundKeepAlive,
          'isScriptPanelExpanded': _isScriptPanelExpanded,
          'searchEngine': _searchEngine,
          'userAgent': _userAgent,
          'fontSize': _fontSize,
          'autoLeaveMode': _autoLeaveMode,
          'isAdBlockEnabled': _isAdBlockEnabled,
          'isNoImageMode': _isNoImageMode,
          'isGlobalMuted': _isGlobalMuted,
        };

        await prefs.setString('last_tabs', jsonEncode(dataToSave));
      } catch (e) {
        debugPrint('Save tabs state error: $e');
      }
    });
    return _saveQueue;
  }

  Future<void> _loadSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final tabsJson = prefs.getString('last_tabs');

      if (tabsJson != null) {
        final data = jsonDecode(tabsJson);
        _isDarkMode = data['isDarkMode'] ?? false;
        _keepScreenOn = data['keepScreenOn'] ?? false;
        _backgroundKeepAlive = data['backgroundKeepAlive'] ?? true;
        _autoLeaveMode = data['autoLeaveMode'] ?? false;
        _isScriptPanelExpanded = data['isScriptPanelExpanded'] ?? false;
        _isAdBlockEnabled = data['isAdBlockEnabled'] ?? true;
        _isNoImageMode = data['isNoImageMode'] ?? false;
        _isGlobalMuted = data['isGlobalMuted'] ?? false;
        _searchEngine = data['searchEngine'] ?? 'Baidu';
        _userAgent = data['userAgent'] ?? defaultUserAgentType;
        _fontSize = data['fontSize'] ?? '普通';

        unawaited(BackgroundKeepAliveService.setEnabled(_backgroundKeepAlive));
        if (_keepScreenOn) {
          await WakelockPlus.enable();
        }
      }

      // 独立持久化读取 browser_no_image_mode，确保冷启动稳定记住全局无图模式开关
      if (prefs.containsKey('browser_no_image_mode')) {
        _isNoImageMode = prefs.getBool('browser_no_image_mode') ?? _isNoImageMode;
      }

      // 独立持久化读取 browser_user_agent，优先级高于 last_tabs，确保冷启动 100% 记住用户选择的 UA
      final savedUa = prefs.getString('browser_user_agent');
      if (savedUa != null && uaMap.containsKey(savedUa)) {
        _userAgent = savedUa;
      }

      // 独立持久化读取 browser_font_size，确保冷启动 100% 记住用户选择的字体大小
      final savedFontSize = prefs.getString('browser_font_size');
      if (savedFontSize != null && fontSizeZoomMap.containsKey(savedFontSize)) {
        _fontSize = savedFontSize;
      }
    } catch (e) {
      debugPrint('Load settings error: $e');
    }
  }

  /// 获取当前平台的默认 User-Agent 类型（PC/桌面端默认为 Desktop，移动端默认为 Mobile）
  static String get defaultUserAgentType {
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      return 'Desktop';
    }
    return 'Mobile';
  }

  static String get desktopUserAgentString {
    if (Platform.isWindows) {
      return 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
    }
    return 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
  }

  static String get mobileUserAgentString {
    if (Platform.isAndroid) {
      return 'Mozilla/5.0 (Linux; Android 14; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Mobile Safari/537.36';
    }
    return 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';
  }

  static String get tabletUserAgentString {
    if (Platform.isAndroid) {
      return 'Mozilla/5.0 (Linux; Android 14; Tablet) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36';
    }
    return 'Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';
  }

  // User Agent
  late String _userAgent = defaultUserAgentType;
  String get userAgent => _userAgent;

  Map<String, String> get uaMap => {
    'Mobile': mobileUserAgentString,
    'Tablet': tabletUserAgentString,
    'Desktop': desktopUserAgentString,
  };

  String getUserAgentString(String? typeOrCustom) {
    final trimmed = typeOrCustom?.trim();
    if (trimmed == null ||
        trimmed.isEmpty ||
        trimmed == '默认' ||
        trimmed == '跟随总设置') {
      return uaMap[_userAgent] ??
          (Platform.isWindows || Platform.isMacOS || Platform.isLinux
              ? desktopUserAgentString
              : mobileUserAgentString);
    }
    if (trimmed == 'Desktop') return desktopUserAgentString;
    if (trimmed == 'Tablet') return tabletUserAgentString;
    if (trimmed == 'Mobile') return mobileUserAgentString;
    return trimmed;
  }

  /// 获取标签页应使用的视图模式（尊重标签独立自定义 UA，未自定义则继承总设置）
  UserPreferredContentMode getPreferredContentModeForTab(BrowserTab tab) {
    final custom = tab.customUserAgent?.trim();
    if (custom == null || custom.isEmpty) {
      return _getPreferredContentMode(_userAgent);
    }
    if (custom == 'Desktop') return UserPreferredContentMode.DESKTOP;
    if (custom == 'Mobile' || custom == 'Tablet') {
      return UserPreferredContentMode.MOBILE;
    }
    final lower = custom.toLowerCase();
    if (lower.contains('mobile') ||
        lower.contains('android') ||
        lower.contains('iphone') ||
        lower.contains('ucweb') ||
        lower.contains('symbian') ||
        lower.contains('nokia')) {
      return UserPreferredContentMode.MOBILE;
    }
    if (lower.contains('windows nt') ||
        lower.contains('macintosh') ||
        lower.contains('x11')) {
      return UserPreferredContentMode.DESKTOP;
    }
    return _getPreferredContentMode(_userAgent);
  }

  void setUserAgent(String type) async {
    if (uaMap.containsKey(type)) {
      _userAgent = type;
      notifyListeners();
      _saveTabsState();
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('browser_user_agent', type);
      } catch (_) {}
      // 仅对未单独覆盖 UA（默认继承总设置）的标签应用全局变更
      for (final tab in _tabs) {
        if (tab.controller != null &&
            (tab.customUserAgent == null || tab.customUserAgent!.trim().isEmpty)) {
          try {
            final effectiveNoImage = isNoImageForTab(tab);
            tab.controller!.setSettings(
              settings: InAppWebViewSettings(
                userAgent: getUserAgentString(type),
                preferredContentMode: _getPreferredContentMode(type),
                supportMultipleWindows: false,
                blockNetworkImage: effectiveNoImage,
                loadsImagesAutomatically: !effectiveNoImage,
              ),
            );
            if (tab == currentTab) {
              tab.controller!.reload();
            }
          } catch (_) {}
        }
      }
    }
  }

  void setSearchEngine(String engine) {
    _searchEngine = engine;
    notifyListeners();
    _saveTabsState();
  }

  String get currentUserAgentString => getUserAgentString(_userAgent);

  UserPreferredContentMode _getPreferredContentMode(String userAgentType) {
    if (userAgentType == 'Desktop') {
      return UserPreferredContentMode.DESKTOP;
    }
    return UserPreferredContentMode.MOBILE;
  }

  /// 异步获取当前临时缓存大小估算字符串（单条目异常不打断总计）
  Future<String> getCacheSizeString() async {
    try {
      final tempDir = await getTemporaryDirectory();
      if (!await tempDir.exists()) return '0.0 MB';
      int totalBytes = 0;
      final stream = tempDir
          .list(recursive: true, followLinks: false)
          .handleError((_, __) {});
      await for (final file in stream) {
        if (file is File) {
          try {
            totalBytes += await file.length();
          } catch (_) {}
        }
      }
      if (totalBytes < 1024) {
        return '$totalBytes B';
      } else if (totalBytes < 1024 * 1024) {
        return '${(totalBytes / 1024).toStringAsFixed(1)} KB';
      }
      return '${(totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    } catch (_) {
      return '0.0 MB';
    }
  }

  /// 清空浏览器缓存
  /// 深度清除：InAppWebView 全局缓存、各活跃标签页控制器缓存、系统临时目录文件
  Future<void> clearCache() async {
    try {
      // 1. 全局清除 InAppWebView 缓存（涵盖所有活跃与非活跃标签页）
      try {
        await InAppWebViewController.clearAllCache();
      } catch (e) {
        debugPrint('clearAllCache error: $e');
      }

      // 2. 异步清理系统临时目录缓存文件（容错跳过被占用条目）
      try {
        final tempDir = await getTemporaryDirectory();
        if (await tempDir.exists()) {
          final stream = tempDir
              .list(recursive: false, followLinks: false)
              .handleError((_, __) {});
          await for (final entity in stream) {
            try {
              await entity.delete(recursive: entity is Directory);
            } catch (_) {}
          }
        }
      } catch (e) {
        debugPrint('Clear temp dir error: $e');
      }

      _safeNotifyListeners();
    } catch (e) {
      debugPrint('clearCache failed: $e');
    }
  }
}
