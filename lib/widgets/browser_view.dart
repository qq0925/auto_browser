import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'dart:collection';
import 'dart:convert';
import 'package:provider/provider.dart';
import 'dart:io';
import '../models/browser_tab.dart';
import '../providers/browser_provider.dart';
import '../providers/script_provider.dart';
import '../services/element_picker_service.dart';
import '../services/media_sniffer_service.dart';
import '../services/script_executor.dart';
import 'download_confirm_dialog.dart';
import 'page_info_dialog.dart';
import '../utils/welcome_manager.dart';

class BrowserView extends StatefulWidget {
  final BrowserTab tab;
  final bool isActive;
  final bool deferWebViewCreation;

  const BrowserView({
    super.key,
    required this.tab,
    this.isActive = true,
    this.deferWebViewCreation = false,
  });

  /// 解析内置资产页面名称（guide.html / test_page.html），避免本地或相对 URL 在三端加载空白
  static String? resolveBuiltinAssetName(String rawUrl) {
    final trimmed = rawUrl.trim().toLowerCase();
    if (trimmed.isEmpty) return null;
    final clean = trimmed.split('#').first.split('?').first;
    final uri = Uri.tryParse(clean);
    final scheme = uri?.scheme ?? '';
    final isLocalOrRelative =
        scheme.isEmpty || scheme == 'file' || scheme == 'about';
    if (!isLocalOrRelative) return null;
    if (clean == 'test_page.html' || clean.endsWith('/test_page.html')) {
      return 'test_page.html';
    }
    if (clean == 'guide.html' || clean.endsWith('/guide.html')) {
      return 'guide.html';
    }
    return null;
  }

  /// 判断是否应当保留当前内置虚拟页地址（防止 WebView2 loadData 产生空/about:blank/data: 回调覆盖真实页面并误触发欢迎页重载）
  static bool shouldPreserveVirtualAssetUrl(
    String currentTabUrl,
    String incomingUrl,
  ) {
    final curAsset = resolveBuiltinAssetName(currentTabUrl);
    final curIsWelcome = currentTabUrl == 'file:///welcome.html' ||
        currentTabUrl == 'file:///welcome_2.html';
    if (curAsset == null && !curIsWelcome) return false;
    final incoming = incomingUrl.trim();
    return incoming.isEmpty ||
        incoming == 'about:blank' ||
        incoming.startsWith('data:text/html');
  }

  @override
  State<BrowserView> createState() => _BrowserViewState();
}

class _BrowserViewState extends State<BrowserView> {
  WebViewEnvironment? _proxyEnvironment;
  String _activeProxyAddr = '';
  bool _isPreparingProxyEnv = false;
  DateTime? _lastWelcomeLoadAt;
  DateTime? _lastAssetLoadAt;
  String? _lastLoadedAssetName;
  bool _hideMediaFloatPill = false;
  final FocusScopeNode _webViewFocusScopeNode =
      FocusScopeNode(debugLabel: 'auok_webview_focus_scope');
  bool _isWindowsWebViewFocusedReady = false;

  /// 通过 rootBundle 加载内置静态网页（解决 file:///guide.html 等相对路径在三端跳转空白的问题）
  Future<bool> _loadBuiltinAssetByName(
    InAppWebViewController controller,
    String rawName,
  ) async {
    final normalized = rawName.trim().toLowerCase();
    if (normalized.contains('welcome')) {
      widget.tab.url = 'file:///welcome.html';
      _loadWelcomePage(controller);
      return true;
    }
    String? assetFile;
    String title = '';
    if (normalized.contains('test_page')) {
      assetFile = 'test_page.html';
      title = 'Auok 脚本引擎全功能交互式测试基准页';
    } else if (normalized.contains('guide')) {
      assetFile = 'guide.html';
      title = 'Auok 浏览器 - 脚本使用教程';
    }
    if (assetFile == null) return false;

    try {
      _lastAssetLoadAt = DateTime.now();
      _lastLoadedAssetName = assetFile;
      final content = await rootBundle.loadString('assets/$assetFile');
      if (!mounted) return false;
      final targetUrl = 'file:///$assetFile';
      widget.tab.url = targetUrl;
      widget.tab.title = title;
      final bp = context.read<BrowserProvider>();
      final idx = bp.tabs.indexOf(widget.tab);
      if (idx != -1) {
        bp.updateTabInfo(idx, targetUrl, title);
      }
      _lastAssetLoadAt = DateTime.now();
      await controller.loadData(
        data: content,
        mimeType: 'text/html',
        encoding: 'utf-8',
        baseUrl: WebUri(targetUrl),
        historyUrl: WebUri(targetUrl),
      );
      return true;
    } catch (e) {
      debugPrint('加载内置网页 $assetFile 失败: $e');
      return false;
    }
  }

  /// 加载双屏起始页并记录时间戳，防止 onUpdateVisitedHistory 短时重入导致二次闪烁重载
  void _loadWelcomePage(InAppWebViewController controller, {int? initialPage}) {
    final targetPage =
        initialPage ?? (widget.tab.lastWelcomePageIndex == 1 ? 1 : 0);
    final now = DateTime.now();
    _lastWelcomeLoadAt = now;
    widget.tab.lastWelcomeLoadAt = now;
    WelcomeManager.getWelcomeContent(initialPage: targetPage).then((content) {
      // 异步返回期间若用户已跳转到真实网址，不再被欢迎页覆写
      if (!mounted || !WelcomeManager.isWelcomeUrl(widget.tab.url)) return;
      final loadedAt = DateTime.now();
      _lastWelcomeLoadAt = loadedAt;
      widget.tab.lastWelcomeLoadAt = loadedAt;
      controller.loadData(
        data: content,
        mimeType: 'text/html',
        encoding: 'utf-8',
        baseUrl: WebUri('file:///welcome.html'),
        historyUrl: WebUri('file:///welcome.html'),
      );
    });
  }

  @override
  void initState() {
    super.initState();
    _syncProxyEnvironment();
  }

  @override
  void dispose() {
    _webViewFocusScopeNode.dispose();
    _proxyEnvironment?.dispose();
    _proxyEnvironment = null;
    super.dispose();
  }

  /// Windows WebView2 在合成纹理模式下需要等待宿主窗口显示、纹理就绪后再同步焦点，
  /// 防止首个标签页在开屏遮挡或 SizedBox 占位阶段提前占死 FocusNode 导致输入法异常
  void _scheduleWindowsWebViewFocusSync({bool resetFirst = false}) {
    if (!Platform.isWindows ||
        !mounted ||
        !widget.isActive ||
        widget.deferWebViewCreation) {
      return;
    }
    if (resetFirst && _isWindowsWebViewFocusedReady) {
      _webViewFocusScopeNode.unfocus();
    }
    if (!_isWindowsWebViewFocusedReady) {
      setState(() {
        _isWindowsWebViewFocusedReady = true;
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.isActive || widget.deferWebViewCreation) {
        return;
      }
      _webViewFocusScopeNode.requestFocus();
      try {
        widget.tab.controller?.evaluateJavascript(
          source: 'try { window.focus(); } catch(_) {}',
        );
      } catch (_) {}
    });
  }

  void _syncProxyEnvironment() {
    if (!Platform.isWindows) return;
    final targetProxy = widget.tab.resolvedProxyAddress ?? '';
    if (targetProxy == _activeProxyAddr) return;

    _activeProxyAddr = targetProxy;
    // 卸载旧环境并置空悬空控制器引用，避免重建完成前脚本误调已销毁 WebView2 实例
    widget.tab.controller = null;
    final oldEnv = _proxyEnvironment;
    _proxyEnvironment = null;
    oldEnv?.dispose();

    if (targetProxy.isEmpty) {
      if (mounted) {
        setState(() {
          _isPreparingProxyEnv = false;
        });
      } else {
        _isPreparingProxyEnv = false;
      }
      return;
    }

    _isPreparingProxyEnv = true;
    final safeTag = targetProxy.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    // 按 tab.id + 代理地址隔离用户目录，防止同代理多窗口争抢同一 WebView2 锁
    final userDataDir =
        '${Directory.systemTemp.path}${Platform.pathSeparator}auok_wv2_proxy_${widget.tab.id}_$safeTag';
    WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(
        userDataFolder: userDataDir,
        additionalBrowserArguments: '--proxy-server=$targetProxy',
      ),
    ).then((env) {
      if (!mounted || _activeProxyAddr != targetProxy) {
        env.dispose();
        return;
      }
      setState(() {
        _proxyEnvironment = env;
        _isPreparingProxyEnv = false;
      });
    }).catchError((e) {
      if (!mounted || _activeProxyAddr != targetProxy) return;
      setState(() {
        _proxyEnvironment = null;
        _isPreparingProxyEnv = false;
      });
    });
  }

  String _normalizeUrl(String input) => BrowserProvider.normalizeUrl(input);

  @override
  void didUpdateWidget(covariant BrowserView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncProxyEnvironment();
    // 失活的后台标签在 IndexedStack 中释放焦点，避免干扰当前前景标签页输入法
    if (!widget.isActive && oldWidget.isActive) {
      _webViewFocusScopeNode.unfocus();
    }
    // 当该标签页从后台切换到前台显示时，检测页面是否处于空白/未加载状态并补救触发加载，同时重同步 Windows 焦点
    if (widget.isActive && !oldWidget.isActive) {
      _checkAndEnsurePageLoaded();
      if (_isWindowsWebViewFocusedReady) {
        _scheduleWindowsWebViewFocusSync(resetFirst: true);
      }
    }
  }

  void _loadTargetUrl(String rawUrl) {
    final targetUrl = _normalizeUrl(rawUrl);
    widget.tab.url = targetUrl;
    if (widget.tab.controller != null) {
      try {
        widget.tab.controller?.loadUrl(
          urlRequest: URLRequest(url: WebUri(targetUrl)),
        );
      } catch (_) {}
    }
  }

  void _checkAndEnsurePageLoaded() async {
    if (WelcomeManager.isWelcomeUrl(widget.tab.url)) {
      return;
    }
    final controller = widget.tab.controller;
    if (controller != null) {
      try {
        final currentUri = await controller.getUrl();
        final currentStr = currentUri?.toString() ?? '';
        if (currentStr.isEmpty || currentStr == 'about:blank') {
          _loadTargetUrl(widget.tab.url);
        }
      } catch (_) {
        _loadTargetUrl(widget.tab.url);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final browserProvider = context.read<BrowserProvider>();
    final scriptProvider = context.read<ScriptProvider>();

    // Build initial user scripts list
    final List<UserScript> initialScripts = [];

    // 禁用点击高亮效果，避免快速点击时的视觉残留
    initialScripts.add(UserScript(
      source: '''
        (function() {
          var style = document.createElement('style');
          style.textContent = '* { -webkit-tap-highlight-color: transparent !important; }';
          document.head.appendChild(style);
        })();
      ''',
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    ));

    if (browserProvider.isDarkMode &&
        browserProvider.nightModeUserScript != null) {
      initialScripts.add(browserProvider.nightModeUserScript!);
    }
    if (scriptProvider.isRecording) {
      initialScripts.add(scriptProvider.recordingUserScript);
    }

    // 仅预注入轻量 DOM 点击辅助函数（AT_DOCUMENT_END）；白鹭 Canvas 游戏探针改为按页面特征自动检测并按需注入
    initialScripts.add(UserScript(
      source: ScriptExecutor.clickHelpersInstallJs,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
    ));

    final isNoImage = browserProvider.isNoImageForTab(widget.tab);

    // 通用/桌面端浮窗广告安全拦截脚本（欢迎页与官方起始页严格加入白名单免拦截）
    if (browserProvider.isAdBlockEnabled) {
      initialScripts.add(UserScript(
        source: '''
          (function() {
            try {
              var href = window.location.href || '';
              if (href.indexOf('welcome.html') !== -1 || href.indexOf('welcome_2.html') !== -1 || href.indexOf('test.txsj.ink') !== -1 || href.indexOf('about:blank') !== -1 || href.indexOf('about:srcdoc') !== -1) {
                return; // 欢迎页免拦截白名单
              }
              var style = document.createElement('style');
              style.id = '_auok_adblock_style';
              style.textContent = '.popup-ad, .app-download-bar, .open-app-btn, .modal-ad, .bottom-ad, #app-banner { display: none !important; }';
              (document.head || document.documentElement).appendChild(style);
            } catch(e) {}
          })();
        ''',
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      ));
    }

    // 无图模式：复用全局一致的 AT_DOCUMENT_START 首帧屏蔽脚本（0ms 拦截闪现）
    if (isNoImage) {
      initialScripts.add(browserProvider.noImageUserScript);
    }
    // 静音模式：按全局/单标签静音设置屏蔽媒体声音
    if (browserProvider.isMutedForTab(widget.tab)) {
      initialScripts.add(browserProvider.muteUserScript);
    }
    // 音视频媒体资源实时嗅探脚本
    initialScripts.add(UserScript(
      source: MediaSnifferService.mediaSnifferJs,
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
    ));

    // 跨平台/Windows 端下载点击主动捕获（解决 WebView2 底层缺失 DownloadStarting 事件的问题）
    initialScripts.add(UserScript(
      source: '''
        (function() {
          function handleDownloadClick(e) {
            try {
              var rawTarget = e.target;
              if (rawTarget && rawTarget.nodeType === 3) {
                rawTarget = rawTarget.parentElement;
              }
              if (!rawTarget) return;

              // 优先查找外层 <a> 链接（解决 <a href="xxx.apk"><button>下载</button></a> 嵌套按钮丢失 href 的问题）
              var target = (rawTarget.closest && rawTarget.closest('a[href]')) ||
                           (rawTarget.closest && rawTarget.closest('a, button'));
              if (!target) {
                target = rawTarget;
                while (target && target.tagName !== 'A' && target.tagName !== 'BUTTON') {
                  target = target.parentElement;
                }
              }
              if (!target) return;

              var href = target.getAttribute('href') || '';
              var downloadAttr = target.getAttribute('download');

              if (!href || href.startsWith('#') || href.startsWith('javascript:')) return;

              var isDownloadExt = /\\.(apk|exe|msi|zip|rar|7z|tar|gz|bz2|dmg|iso|pkg|pdf|mp3|mp4|flv|mkv|avi|mov|docx|xlsx|pptx|torrent|deb|rpm|appx|msix)(\\?.*)?\$/i.test(href);

              if (downloadAttr !== null || isDownloadExt) {
                var fullUrl = target.href || '';
                if (!fullUrl && href) {
                  try {
                    fullUrl = new URL(href, window.location.href).href;
                  } catch(_) {
                    fullUrl = href;
                  }
                }
                if (fullUrl && (fullUrl.startsWith('http://') || fullUrl.startsWith('https://'))) {
                  e.preventDefault();
                  e.stopPropagation();
                  var suggestedName = downloadAttr || '';
                  if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
                    window.flutter_inappwebview.callHandler('onFileDownloadClick', fullUrl, suggestedName);
                  }
                }
              }
            } catch(err) {}
          }
          document.addEventListener('click', handleDownloadClick, true);
        })();
      ''',
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    ));

    // 全局接管 window.open 与弹窗，将弹窗平滑转为当前标签页导航，杜绝 Chromium 弹窗拒绝导致的死循环刷新
    initialScripts.add(UserScript(
      source: '''
        (function() {
          try {
            var _origOpen = window.open;
            window.open = function(url, target, features) {
              function navigateCurrent(targetUrl) {
                if (!targetUrl || typeof targetUrl !== 'string') return;
                var trimmed = targetUrl.trim();
                if (!trimmed || trimmed === 'about:blank' || trimmed.startsWith('javascript:')) return;
                try {
                  window.location.href = new URL(trimmed, window.location.href).href;
                } catch(_) {
                  window.location.href = trimmed;
                }
              }

              var proxyWin = {
                closed: false,
                name: target || '',
                opener: window,
                parent: window,
                top: window,
                self: null,
                window: null,
                close: function() { this.closed = true; },
                focus: function() {},
                blur: function() {},
                postMessage: function() {},
                document: {
                  write: function() {},
                  writeln: function() {},
                  open: function() { return this; },
                  close: function() {}
                },
                location: {
                  get href() { return window.location.href; },
                  set href(val) { navigateCurrent(val); },
                  replace: function(val) { navigateCurrent(val); },
                  assign: function(val) { navigateCurrent(val); },
                  reload: function() { window.location.reload(); }
                }
              };
              proxyWin.self = proxyWin;
              proxyWin.window = proxyWin;

              if (url && typeof url === 'string') {
                navigateCurrent(url);
              }
              return proxyWin;
            };

            // 自动降级所有 target="_blank" 链接与表单为当前窗口加载，防御多窗口拦截导致的刷新
            document.addEventListener('click', function(e) {
              try {
                var a = e.target && e.target.closest ? e.target.closest('a') : null;
                if (a && a.target === '_blank') {
                  a.target = '_self';
                }
              } catch(_) {}
            }, true);

            document.addEventListener('submit', function(e) {
              try {
                if (e.target && e.target.target === '_blank') {
                  e.target.target = '_self';
                }
              } catch(_) {}
            }, true);
          } catch(e) {}
        })();
      ''',
      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    ));

    // 全局字体大小自适应注入 (跨平台通用 CSS zoom + text-size-adjust)
    final zoomVal = browserProvider.textZoom;
    final zoomRatio = (zoomVal / 100.0).toStringAsFixed(2);
    if (zoomVal != 100) {
      initialScripts.add(UserScript(
        source: '''
          (function() {
            try {
              var s = document.createElement('style');
              s.id = 'auok-font-size-adjust';
              s.appendChild(document.createTextNode('body { zoom: $zoomRatio !important; -webkit-text-size-adjust: $zoomVal% !important; text-size-adjust: $zoomVal% !important; }'));
              (document.head || document.documentElement).appendChild(s);

              if (document.readyState === 'loading') {
                document.addEventListener('DOMContentLoaded', function() {
                  if (document.body) document.body.style.zoom = '$zoomRatio';
                });
              } else if (document.body) {
                document.body.style.zoom = '$zoomRatio';
              }
            } catch(e) {}
          })();
        ''',
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
      ));
    }

    final isDarkMode =
        context.select<BrowserProvider, bool>((bp) => bp.isDarkMode);

    return Container(
      color: isDarkMode ? Colors.black : Colors.white,
      child: Stack(
        children: [
          if (Platform.isWindows &&
              (_isPreparingProxyEnv || widget.deferWebViewCreation))
            Container(
              color: isDarkMode ? Colors.black : Colors.white,
              child: _isPreparingProxyEnv
                  ? const Center(child: CircularProgressIndicator())
                  : null,
            )
          else
            ExcludeFocus(
              excluding: !widget.isActive ||
                  (Platform.isWindows && !_isWindowsWebViewFocusedReady),
              child: FocusScope(
                node: _webViewFocusScopeNode,
                canRequestFocus: widget.isActive &&
                    (!Platform.isWindows || _isWindowsWebViewFocusedReady),
                child: InAppWebView(
              key: ValueKey('${widget.tab.id}_$_activeProxyAddr'),
              webViewEnvironment:
                  Platform.isWindows ? _proxyEnvironment : null,
            initialUrlRequest: !WelcomeManager.isWelcomeUrl(widget.tab.url)
                ? URLRequest(url: WebUri(_normalizeUrl(widget.tab.url)))
                : null,
            contextMenu: ContextMenu(
              menuItems: [
                ContextMenuItem(
                  id: 1,
                  title: "剪切",
                  action: () async {
                    try {
                      await widget.tab.controller?.evaluateJavascript(
                        source: "document.execCommand('cut');",
                      );
                    } catch (_) {}
                  },
                ),
                ContextMenuItem(
                  id: 2,
                  title: "复制",
                  action: () async {
                    try {
                      await widget.tab.controller?.evaluateJavascript(
                        source: "document.execCommand('copy');",
                      );
                    } catch (_) {}
                  },
                ),
                ContextMenuItem(
                  id: 3,
                  title: "粘贴",
                  action: () async {
                    try {
                      final data = await Clipboard.getData(Clipboard.kTextPlain);
                      final clipText = data?.text;
                      if (clipText != null && clipText.isNotEmpty) {
                        final jsonText = jsonEncode(clipText);
                        await widget.tab.controller?.evaluateJavascript(
                          source: """
                            (function() {
                              var el = document.activeElement;
                              if (!el || el === document.body) {
                                var sel = window.getSelection();
                                if (sel && sel.anchorNode) {
                                  var node = sel.anchorNode;
                                  if (node.nodeType === 3) node = node.parentElement;
                                  if (node && (node.tagName === 'INPUT' || node.tagName === 'TEXTAREA' || node.isContentEditable)) {
                                    el = node;
                                  }
                                }
                              }
                              var text = $jsonText;
                              if (el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) {
                                try { if (typeof el.focus === 'function') el.focus(); } catch(_) {}
                                var start = 0, end = 0;
                                try {
                                  start = el.selectionStart || 0;
                                  end = el.selectionEnd || 0;
                                } catch(_) {
                                  start = (el.value || '').length;
                                  end = start;
                                }
                                var val = el.value || '';
                                el.value = val.substring(0, start) + text + val.substring(end);
                                try {
                                  el.selectionStart = el.selectionEnd = start + text.length;
                                } catch(_) {}
                                el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
                                el.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
                              } else if (el && el.isContentEditable) {
                                document.execCommand('insertText', false, text);
                              } else {
                                try {
                                  document.execCommand('insertText', false, text);
                                } catch(e) {
                                  try { document.execCommand('paste'); } catch(e2) {}
                                }
                              }
                            })();
                          """,
                        );
                      }
                    } catch (_) {}
                  },
                ),
                ContextMenuItem(
                  id: 4,
                  title: "全选",
                  action: () async {
                    try {
                      await widget.tab.controller?.evaluateJavascript(
                        source: "document.execCommand('selectAll');",
                      );
                    } catch (_) {}
                  },
                ),
                ContextMenuItem(
                  id: 5,
                  title: "在新标签页打开",
                  action: () async {
                    final browserProvider = context.read<BrowserProvider>();
                    try {
                      final rawResult =
                          await widget.tab.controller?.evaluateJavascript(
                        source: """
                          (function() {
                            try {
                              // 1. 尝试从选区或活动元素提取最近的超链接 A.href
                              var sel = window.getSelection();
                              var selText = sel ? sel.toString().trim() : '';

                              if (sel && sel.rangeCount > 0) {
                                var range = sel.getRangeAt(0);
                                var node = range.commonAncestorContainer;
                                while (node && node !== document.body && node.nodeName !== 'A') {
                                  node = node.parentNode;
                                }
                                if (node && node.nodeName === 'A' && node.href) {
                                  return JSON.stringify({ type: 'url', value: node.href });
                                }
                                // 检查选区碎片内是否包含 <a>
                                if (range.cloneContents) {
                                  var fragment = range.cloneContents();
                                  var aInFrag = fragment.querySelector ? fragment.querySelector('a') : null;
                                  if (aInFrag && aInFrag.href) {
                                    return JSON.stringify({ type: 'url', value: aInFrag.href });
                                  }
                                }
                              }

                              // 2. 尝试从当前焦点元素或点击锚点读取 A.href
                              var active = document.activeElement;
                              var closestA = active ? (active.closest ? active.closest('a') : null) : null;
                              if (closestA && closestA.href) {
                                return JSON.stringify({ type: 'url', value: closestA.href });
                              }

                              // 3. 若无 <a> 标签，检查选中的文字本身是否是 URL 网址或域名
                              if (selText) {
                                var lower = selText.toLowerCase();
                                var isHttpUrl = lower.indexOf('http://') === 0 ||
                                    lower.indexOf('https://') === 0 ||
                                    lower.indexOf('file://') === 0 ||
                                    lower.indexOf('about:') === 0;
                                var isDomainUrl = lower.indexOf('.') !== -1 &&
                                    lower.indexOf(' ') === -1 &&
                                    lower.length >= 4;
                                if (isHttpUrl) {
                                  return JSON.stringify({ type: 'url', value: selText });
                                } else if (isDomainUrl) {
                                  return JSON.stringify({ type: 'url', value: 'https://' + selText });
                                } else {
                                  // 4. 普通关键词，作为搜索词在新标签页打开
                                  return JSON.stringify({ type: 'search', value: selText });
                                }
                              }
                            } catch(e) {}
                            return null;
                          })();
                        """,
                      );

                      if (rawResult != null &&
                          rawResult.toString().isNotEmpty &&
                          rawResult.toString() != 'null') {
                        String targetUrl = '';
                        try {
                          final parsed = jsonDecode(rawResult.toString());
                          if (parsed is Map) {
                            final type = parsed['type']?.toString();
                            final val = parsed['value']?.toString() ?? '';
                            if (type == 'url' && val.isNotEmpty) {
                              targetUrl = val;
                            } else if (type == 'search' && val.isNotEmpty) {
                              final engine = browserProvider.searchEngine;
                              if (engine == 'Bing') {
                                targetUrl =
                                    'https://www.bing.com/search?q=${Uri.encodeComponent(val)}';
                              } else if (engine == 'Google') {
                                targetUrl =
                                    'https://www.google.com/search?q=${Uri.encodeComponent(val)}';
                              } else {
                                targetUrl =
                                    'https://www.baidu.com/s?wd=${Uri.encodeComponent(val)}';
                              }
                            }
                          }
                        } catch (_) {
                          final str = rawResult.toString().trim();
                          if (str.startsWith('http')) targetUrl = str;
                        }

                        if (targetUrl.isNotEmpty) {
                          browserProvider.addTab(initialUrl: targetUrl);
                        }
                      }
                    } catch (_) {}
                  },
                ),
              ],
              settings: ContextMenuSettings(
                hideDefaultSystemContextMenuItems: true,
              ),
            ),
            initialSettings: InAppWebViewSettings(
              isInspectable: true,
              mediaPlaybackRequiresUserGesture: false,
              allowsInlineMediaPlayback: true,
              iframeAllow: "camera; microphone",
              iframeAllowFullscreen: true,
              transparentBackground: false,
              // ====== 1. 全局核心渲染与主流兼容性支持 ======
              javaScriptEnabled: true,
              domStorageEnabled: true,
              databaseEnabled: true,
              mixedContentMode: MixedContentMode.MIXED_CONTENT_ALWAYS_ALLOW,
              thirdPartyCookiesEnabled: true,
              javaScriptCanOpenWindowsAutomatically: true,
              allowFileAccess: true,
              allowContentAccess: true,
              cacheMode: CacheMode.LOAD_DEFAULT,
              saveFormData: true,

              // ====== 2. 移动端视口与排版兼容性 (WAP / 老旧网站 / 响应式) ======
              useWideViewPort: true, // 开启宽视口模式，老旧非响应式网页自动缩放适配屏幕
              loadWithOverviewMode: true, // 概览缩放模式，避免大图或宽表格撑破屏幕
              supportZoom: true,
              builtInZoomControls: true,
              displayZoomControls: false, // 隐藏 Android 屏幕上过时的 +/- 浮动缩放按钮
              textZoom: browserProvider.textZoom, // 响应用户设定的网页字体大小缩放 (75% ~ 130%)

              // ====== 3. 多窗口与新标签页支持 (保持 false 以免 Android Chromium 在 onCreateWindow 拦截丢失 target_blank 链接并陷入刷新死循环) ======
              supportMultipleWindows: false,
              useShouldOverrideUrlLoading: true,
              geolocationEnabled: true,
              safeBrowsingEnabled: false,
              userAgent:
                  browserProvider.getUserAgentString(widget.tab.customUserAgent),
              preferredContentMode:
                  browserProvider.getPreferredContentModeForTab(widget.tab),
              useHybridComposition: true,
              useOnDownloadStart: true,
              allowsLinkPreview: false, // 禁用 iOS 链接预览
              allowsBackForwardNavigationGestures: !Platform.isWindows, // 仅在移动端开启滑动前进后退手势，Windows PC 端禁用以避免触控板/鼠标误触后退
              forceDark: browserProvider.isDarkMode
                  ? ForceDark.ON
                  : ForceDark.OFF,
              algorithmicDarkeningAllowed: browserProvider.isDarkMode,
              blockNetworkImage: isNoImage,
              loadsImagesAutomatically: !isNoImage,
              contentBlockers: !Platform.isWindows
                  ? [
                      if (browserProvider.isAdBlockEnabled) ...[
                        ContentBlocker(
                          trigger: ContentBlockerTrigger(
                            urlFilter:
                                ".*(doubleclick\\.net|googlesyndication\\.com|adservice\\.google|pos\\.baidu\\.com|cpro\\.baidustatic\\.com|eclick\\.baidu\\.com|ad\\.toutiao\\.com|adnxs\\.com|popads\\.net|adroll\\.com).*",
                            unlessTopUrl: [
                              ".*welcome.*",
                              ".*test\\.txsj\\.ink.*",
                              "file:///.*",
                              "about:blank",
                            ],
                            unlessDomain: [
                              "test.txsj.ink",
                              "txsj.ink",
                            ],
                          ),
                          action: ContentBlockerAction(
                            type: ContentBlockerActionType.BLOCK,
                          ),
                        ),
                        ContentBlocker(
                          trigger: ContentBlockerTrigger(
                            urlFilter: ".*",
                            unlessTopUrl: [
                              ".*welcome.*",
                              ".*test\\.txsj\\.ink.*",
                              "file:///.*",
                              "about:blank",
                            ],
                            unlessDomain: [
                              "test.txsj.ink",
                              "txsj.ink",
                            ],
                            resourceType: [
                              ContentBlockerTriggerResourceType.IMAGE,
                              ContentBlockerTriggerResourceType.RAW,
                              ContentBlockerTriggerResourceType.SCRIPT,
                            ],
                          ),
                          action: ContentBlockerAction(
                            type: ContentBlockerActionType.CSS_DISPLAY_NONE,
                            selector:
                                ".ad, .ads, .advert, .advertisement, [id^='ad-'], [class^='ad-'], .popup-ad, .app-download-bar, .open-app-btn, .modal-ad, .bottom-ad, #app-banner",
                          ),
                        ),
                      ],
                      if (isNoImage)
                        ContentBlocker(
                          trigger: ContentBlockerTrigger(
                            urlFilter: ".*",
                            unlessTopUrl: [
                              ".*welcome.*",
                              ".*test\\.txsj\\.ink.*",
                              "file:///.*",
                              "about:blank",
                            ],
                            unlessDomain: [
                              "test.txsj.ink",
                              "txsj.ink",
                            ],
                            resourceType: [
                              ContentBlockerTriggerResourceType.IMAGE,
                            ],
                          ),
                          action: ContentBlockerAction(
                            type: ContentBlockerActionType.BLOCK,
                          ),
                        ),
                    ]
                  : [],
            ),
            initialUserScripts:
                UnmodifiableListView<UserScript>(initialScripts),
            onWebViewCreated: (controller) async {
              widget.tab.setController(controller);

              // 关键加固：在 WebView 内核创建完成的第一时间显式调用 setSettings
              // 解决 Windows WebView2 等平台冷启动时 initialSettings.userAgent 未能立即生效导致的 UA 错乱问题
              try {
                final targetUa =
                    browserProvider.getUserAgentString(widget.tab.customUserAgent);
                final targetMode =
                    browserProvider.getPreferredContentModeForTab(widget.tab);
                final noImageEnabled = browserProvider.isNoImageForTab(widget.tab);
                await controller.setSettings(
                  settings: InAppWebViewSettings(
                    userAgent: targetUa,
                    preferredContentMode: targetMode,
                    supportMultipleWindows: false,
                    textZoom: browserProvider.textZoom,
                    blockNetworkImage: noImageEnabled,
                    loadsImagesAutomatically: !noImageEnabled,
                  ),
                );
                if (browserProvider.textZoom != 100) {
                  browserProvider.applyFontSizeToController(controller);
                }
              } catch (_) {}

              // Windows 端等待首帧纹理与 Bounds 位置绑定完成后再统一激活焦点，避免首个标签页输入法异常
              if (Platform.isWindows) {
                Future.delayed(const Duration(milliseconds: 120), () {
                  _scheduleWindowsWebViewFocusSync();
                });
              }

              // Check if we need to load welcome page (new tab or empty url)
              if (WelcomeManager.isWelcomeUrl(widget.tab.url)) {
                _loadWelcomePage(controller);
              } else {
                final targetUrl = _normalizeUrl(widget.tab.url);
                widget.tab.url = targetUrl;
                // 跨平台与 Windows WebView2 离屏补强：延迟检查底层 initialUrlRequest 是否已启动，若未启动则调用 loadUrl
                Future.delayed(const Duration(milliseconds: 300), () async {
                  if (!mounted) return;
                  try {
                    final cur = await controller.getUrl();
                    final curStr = cur?.toString() ?? '';
                    if (curStr.isEmpty || curStr == 'about:blank') {
                      controller.loadUrl(
                        urlRequest: URLRequest(url: WebUri(targetUrl)),
                      );
                    }
                  } catch (_) {
                    controller.loadUrl(
                      urlRequest: URLRequest(url: WebUri(targetUrl)),
                    );
                  }
                });
              }

              // 同步记录双屏起始页当前停留屏号（0: 第一屏首页，1: 第二屏副页）
              controller.addJavaScriptHandler(
                handlerName: 'auokWelcomePageChanged',
                callback: (args) {
                  if (args.isNotEmpty) {
                    final raw = args[0];
                    final pageIdx = (raw == 1 ||
                            raw == '1' ||
                            (raw is num && raw.toInt() == 1))
                        ? 1
                        : 0;
                    widget.tab.lastWelcomePageIndex = pageIdx;
                  }
                },
              );

              // Add JavaScript Handler for ScriptRunner
              controller.addJavaScriptHandler(
                handlerName: 'ScriptRunner',
                callback: (args) {
                  if (args.isNotEmpty) {
                    scriptProvider.handleScriptMessage(args[0].toString());
                  }
                },
              );

              // 注册文件下载点击主动拦截处理器 (解决 Windows/WebView2 无 DownloadStarting 回调问题)
              controller.addJavaScriptHandler(
                handlerName: 'onFileDownloadClick',
                callback: (args) async {
                  if (args.isNotEmpty) {
                    final rawUrl = args[0]?.toString() ?? '';
                    final suggestedName =
                        args.length > 1 && args[1] != null && args[1].toString().isNotEmpty
                            ? args[1].toString()
                            : null;
                    if (rawUrl.isNotEmpty) {
                      _triggerDownload(controller, rawUrl, suggestedFilename: suggestedName);
                    }
                  }
                },
              );

              // 注册音视频嗅探回传通道
              controller.addJavaScriptHandler(
                handlerName: 'auokMediaDetected',
                callback: (args) {
                  if (args.isNotEmpty) {
                    final mediaUrl = args[0]?.toString() ?? '';
                    if (MediaSnifferService.isMediaUrl(mediaUrl)) {
                      final before = widget.tab.detectedMediaUrls.length;
                      widget.tab.addDetectedMedia(mediaUrl);
                      if (widget.tab.detectedMediaUrls.length != before && mounted) {
                        setState(() {});
                      }
                    }
                  }
                },
              );

              // 注册网页元素拾取回调通道
              controller.addJavaScriptHandler(
                handlerName: 'auokElementPicked',
                callback: (args) {
                  if (args.isNotEmpty) {
                    try {
                      final info = PickedElementInfo.fromJsonString(
                          args[0].toString());
                      ElementPickerService.onPicked?.call(widget.tab, info);
                    } catch (_) {}
                  }
                },
              );

              // 注册内置资产页跳转通道（教程页 <-> 测试基准页，Windows WebView2 / Android / iOS 通用）
              controller.addJavaScriptHandler(
                handlerName: 'auokNavigateAsset',
                callback: (args) async {
                  if (args.isNotEmpty) {
                    final target = args[0]?.toString() ?? '';
                    await _loadBuiltinAssetByName(controller, target);
                  }
                },
              );

              // Recording and Night Mode scripts are now in initialUserScripts
              // This ensures they inject at the earliest possible moment
            },
            onConsoleMessage: (controller, consoleMessage) {
              widget.tab.addConsoleLog(
                consoleMessage.messageLevel.toString(),
                consoleMessage.message,
              );
            },
            onLoadResource: (controller, resource) {
              final resUrl = resource.url?.toString() ?? '';
              if (MediaSnifferService.isMediaUrl(resUrl)) {
                final before = widget.tab.detectedMediaUrls.length;
                widget.tab.addDetectedMedia(resUrl);
                if (widget.tab.detectedMediaUrls.length != before && mounted) {
                  setState(() {});
                }
              }
            },
            onLongPressHitTestResult: (controller, hitTestResult) async {
              // 检查是否长按了链接
              if (hitTestResult.type ==
                      InAppWebViewHitTestResultType.SRC_ANCHOR_TYPE ||
                  hitTestResult.type ==
                      InAppWebViewHitTestResultType.SRC_IMAGE_ANCHOR_TYPE) {
                final url = hitTestResult.extra;
                if (url != null && url.isNotEmpty) {
                  // 显示自定义菜单
                  _showLinkActionSheet(context, browserProvider, url);
                }
              }
            },
            onLoadStart: (controller, url) {
              widget.tab.markLoadStarted();
              widget.tab.clearPageDiagnostics();
              if (_hideMediaFloatPill && mounted) {
                setState(() => _hideMediaFloatPill = false);
              } else {
                _hideMediaFloatPill = false;
              }
              if (url != null) {
                final rawUrlStr = url.toString();
                final effectiveUrl =
                    BrowserView.shouldPreserveVirtualAssetUrl(
                            widget.tab.url, rawUrlStr)
                        ? widget.tab.url
                        : rawUrlStr;
                widget.tab.url = effectiveUrl;

                final index = browserProvider.tabs.indexOf(widget.tab);
                if (index != -1) {
                  if (index == browserProvider.currentIndex) {
                    browserProvider.updateTabProgress(0.0);
                  }

                  if (effectiveUrl != 'about:blank' &&
                      !effectiveUrl.endsWith('welcome.html') &&
                      BrowserView.resolveBuiltinAssetName(effectiveUrl) ==
                          null) {
                    try {
                      final historyItem = browserProvider.history.firstWhere(
                        (item) => item.url == effectiveUrl,
                      );
                      widget.tab.title = historyItem.title;
                    } catch (_) {}
                  }
                }
              }
            },
            onLoadStop: (controller, url) async {
              widget.tab.markLoadStopped();
              if (url != null) {
                final index = browserProvider.tabs.indexOf(widget.tab);

                if (index != -1) {
                  if (index == browserProvider.currentIndex) {
                    browserProvider.updateTabProgress(1.0);
                  }

                  final isScriptExecuting =
                      widget.tab.isExecutingScript || scriptProvider.isExecuting;

                  // Fallback injection for Night Mode (especially for PC/Desktop)
                  if (browserProvider.isDarkMode) {
                    try {
                      browserProvider.injectNightMode(controller);
                    } catch (_) {}

                    // 仅保留一次短延时补强（500ms），避免长达 3.2 秒的循环占用 IPC
                    if (Platform.isWindows && !isScriptExecuting) {
                      await Future.delayed(const Duration(milliseconds: 500));
                      if (mounted && browserProvider.isDarkMode) {
                        try {
                          browserProvider.injectNightMode(controller);
                        } catch (_) {}
                      }
                    }
                  }

                  if (!mounted) return;

                  // 非自动化脚本高速循环期间，自动探测当前标签页是否为白鹭(Egret)/Canvas游戏并按需注入探针
                  if (!isScriptExecuting) {
                    try {
                      final detected = await controller.evaluateJavascript(
                          source: ScriptExecutor.egretDetectJs);
                      final isEgret =
                          detected == true || detected?.toString() == 'true';
                      widget.tab.isEgretGame = isEgret;
                      if (isEgret) {
                        await controller.evaluateJavascript(
                            source: ScriptExecutor.egretCanvasProbeJs);
                      }
                    } catch (_) {}
                  }

                  if (!mounted) return;

                  // 补强注入网页字体缩放
                  if (browserProvider.textZoom != 100) {
                    try {
                      browserProvider.applyFontSizeToController(controller);
                    } catch (_) {}
                  }

                  // 补强注入无图模式（兜底处理异步延迟生成的图片元素，不再重复叠加 UserScript）
                  if (browserProvider.isNoImageForTab(widget.tab)) {
                    try {
                      await browserProvider.injectNoImageMode(controller);
                    } catch (_) {}
                  }

                  // 补强静音与媒体扫描
                  if (browserProvider.isMutedForTab(widget.tab)) {
                    try {
                      await browserProvider.injectMuteMode(controller);
                    } catch (_) {}
                  }
                  if (!isScriptExecuting) {
                    try {
                      await controller.evaluateJavascript(
                          source: MediaSnifferService.mediaSnifferJs);
                    } catch (_) {}
                  }

                  if (!mounted) return;

                  if (scriptProvider.isRecording &&
                      index == browserProvider.currentIndex) {
                    try {
                      await controller.evaluateJavascript(
                          source: ScriptProvider.recordingJs);
                    } catch (_) {}
                  }

                  if (!mounted) return;

                  String? title;
                  try {
                    if (Platform.isWindows) {
                      // Windows workaround: getTitle() is buggy, use JS
                      final result = await controller.evaluateJavascript(
                          source: "document.title");
                      title = result?.toString();
                    } else {
                      // Mobile: use standard API
                      title = await controller.getTitle();
                    }
                  } catch (_) {}

                  // Retry getting title if empty (common on Desktop/fast loads); 自动化执行期间跳过延时轮询
                  if ((title == null || title.isEmpty) &&
                      mounted &&
                      !isScriptExecuting) {
                    await Future.delayed(const Duration(milliseconds: 500));
                    if (mounted) {
                      try {
                        if (Platform.isWindows) {
                          final result = await controller.evaluateJavascript(
                              source: "document.title");
                          title = result?.toString();
                        } else {
                          title = await controller.getTitle();
                        }
                      } catch (_) {}
                    }
                  }

                  if (!mounted) return;

                  // 仅当首个标题仍为空或 SPA 切路由时短窗探测 2 次，减少无谓 IPC 轮询
                  if (Platform.isWindows && !isScriptExecuting) {
                    for (int i = 0; i < 2; i++) {
                      await Future.delayed(const Duration(milliseconds: 500));
                      if (!mounted) break;
                      try {
                        final result = await controller.evaluateJavascript(
                            source: "document.title");
                        final newTitle = result?.toString();
                        if (newTitle != null &&
                            newTitle.isNotEmpty &&
                            newTitle != title &&
                            mounted) {
                          title = newTitle;
                          final currentIndex =
                              browserProvider.tabs.indexOf(widget.tab);
                          if (currentIndex != -1) {
                            browserProvider.updateTabInfo(
                                currentIndex, url.toString(), title);
                          }
                        }
                      } catch (_) {
                        break;
                      }
                    }
                  }

                  if (!mounted) return;

                  final rawUrlStr = url.toString();
                  final effectiveUrl =
                      BrowserView.shouldPreserveVirtualAssetUrl(
                              widget.tab.url, rawUrlStr)
                          ? widget.tab.url
                          : rawUrlStr;

                  // Handle default page title
                  if (BrowserView.resolveBuiltinAssetName(effectiveUrl) ==
                          null &&
                      WelcomeManager.isWelcomeUrl(effectiveUrl)) {
                    title = '欢迎使用';
                  } else if ((title == null || title.isEmpty) &&
                      effectiveUrl.startsWith('http')) {
                    title = effectiveUrl;
                  }

                  if (title != null && mounted) {
                    final currentIndex =
                        browserProvider.tabs.indexOf(widget.tab);
                    if (currentIndex != -1) {
                      browserProvider.updateTabInfo(
                          currentIndex, effectiveUrl, title);
                      // 仅将真实网页（http/https）加入全局历史记录，避免欢迎页占用历史空间
                      if (effectiveUrl.startsWith('http') &&
                          !WelcomeManager.isWelcomeUrl(effectiveUrl)) {
                        browserProvider.addToHistory(effectiveUrl, title);
                      }
                    }
                  }

                  if (!mounted) return;

                  // Update navigation state
                  try {
                    final canGoBack = await controller.canGoBack();
                    final canGoForward = await controller.canGoForward();
                    final currentIndex =
                        browserProvider.tabs.indexOf(widget.tab);
                    if (currentIndex != -1 && mounted) {
                      browserProvider.updateTabNavigationState(
                          currentIndex, canGoBack, canGoForward);
                    }
                  } catch (_) {}
                }
              }
            },
            onProgressChanged: (controller, progress) {
              final index = browserProvider.tabs.indexOf(widget.tab);
              if (index != -1) {
                if (index == browserProvider.currentIndex) {
                  browserProvider.updateTabProgress(progress / 100.0);
                } else {
                  browserProvider.tabs[index].progress = progress / 100.0;
                }
              }
            },
            onTitleChanged: (controller, title) {
              if (title != null) {
                String displayTitle = title;
                if (displayTitle.isEmpty) {
                  displayTitle =
                      widget.tab.url; // Fallback to URL if title is empty
                }
                widget.tab.title = displayTitle;
                final index = browserProvider.tabs.indexOf(widget.tab);
                if (index != -1) {
                  // Update provider to notify listeners (UI update) and persist state
                  browserProvider.updateTabInfo(
                      index, widget.tab.url, displayTitle);
                  // Also update history title if it's the current page
                  browserProvider.updateHistoryTitle(
                      widget.tab.url, displayTitle);
                }
              }
            },
            onUpdateVisitedHistory: (controller, url, androidIsReload) async {
              final index = browserProvider.tabs.indexOf(widget.tab);
              if (index != -1 && mounted) {
                try {
                  final canGoBack = await controller.canGoBack();
                  final canGoForward = await controller.canGoForward();
                  browserProvider.updateTabNavigationState(
                      index, canGoBack, canGoForward);
                } catch (_) {}

                if (url != null) {
                  final rawUrlStr = url.toString();
                  final isTransientBlank = rawUrlStr.trim().isEmpty ||
                      rawUrlStr == 'about:blank' ||
                      rawUrlStr.startsWith('data:text/html');
                  final effectiveUrl =
                      BrowserView.shouldPreserveVirtualAssetUrl(
                              widget.tab.url, rawUrlStr)
                          ? widget.tab.url
                          : rawUrlStr;
                  widget.tab.url = effectiveUrl;

                  // 仅当真正历史导航到明确的 welcome 地址时才重载起始页，禁止对空字符串 "" 或 loadData 过渡的 about:blank 误触发
                  if (!isTransientBlank &&
                      WelcomeManager.isWelcomeUrl(rawUrlStr)) {
                    // 仅当距离上次加载起始页超过 800ms（例如从普通网页后退回起始页）时重载，避免初始 loadData 触发二次重载
                    final lastLoadAt =
                        widget.tab.lastWelcomeLoadAt ?? _lastWelcomeLoadAt;
                    final shouldReloadWelcome = lastLoadAt == null ||
                        DateTime.now().difference(lastLoadAt) >
                            const Duration(milliseconds: 800);
                    if (shouldReloadWelcome) {
                      _loadWelcomePage(controller);
                    }
                    browserProvider.updateTabInfo(index, rawUrlStr, '欢迎使用');
                  } else if (!isTransientBlank &&
                      BrowserView.resolveBuiltinAssetName(rawUrlStr) != null) {
                    final assetName =
                        BrowserView.resolveBuiltinAssetName(rawUrlStr)!;
                    final recentlyLoadedSame = _lastLoadedAssetName == assetName &&
                        _lastAssetLoadAt != null &&
                        DateTime.now().difference(_lastAssetLoadAt!) <=
                            const Duration(milliseconds: 900);
                    if (!recentlyLoadedSame) {
                      _loadBuiltinAssetByName(controller, assetName);
                    }
                  } else if (widget.tab.isExecutingScript) {
                    // 自动化执行期间直接沿用当前标题，避免额外 evaluateJavascript('document.title') 争抢 IPC
                    browserProvider.updateTabInfo(
                        index, effectiveUrl, widget.tab.title);
                  } else {
                    String? title;
                    try {
                      if (Platform.isWindows) {
                        final res = await controller.evaluateJavascript(
                            source: "document.title");
                        title = res?.toString();
                      } else {
                        title = await controller.getTitle();
                      }
                    } catch (_) {}
                    if (title != null && title.isNotEmpty) {
                      browserProvider.updateTabInfo(index, effectiveUrl, title);
                    } else {
                      browserProvider.updateTabInfo(
                          index, effectiveUrl, widget.tab.title);
                    }
                  }
                }
              }
            },
            onCreateWindow: (controller, createWindowAction) async {
              String? targetUrl = createWindowAction.request.url?.toString();
              if (targetUrl == null ||
                  targetUrl.isEmpty ||
                  targetUrl == 'about:blank') {
                try {
                  final hitTest = await controller.getHitTestResult();
                  if (hitTest?.extra != null && hitTest!.extra!.isNotEmpty) {
                    targetUrl = hitTest.extra;
                  }
                } catch (_) {}
              }
              if (targetUrl != null &&
                  targetUrl.isNotEmpty &&
                  targetUrl != 'about:blank') {
                // 平滑在当前窗口中直接加载，保持脚本引擎与会话连贯
                await controller.loadUrl(urlRequest: URLRequest(url: WebUri(targetUrl)));
                return true;
              }
              return false;
            },
            shouldOverrideUrlLoading: (controller, navigationAction) async {
              final uri = navigationAction.request.url;
              final method = navigationAction.request.method;
              
              // 1. 表单 POST 请求必须直接放行，杜绝 Android 重载导致丢 Body 或被降级为 GET
              if (method == 'POST') {
                return NavigationActionPolicy.ALLOW;
              }

              if (uri != null) {
                final scheme = uri.scheme.toLowerCase();
                // 拦截非 Web 协议 (如 intent://, weixin://, alipays:// 等)，防止 Android WebView 抛出 net::ERR_UNKNOWN_URL_SCHEME 导致页面死循环刷新
                if (scheme.isNotEmpty &&
                    scheme != 'http' &&
                    scheme != 'https' &&
                    scheme != 'file' &&
                    scheme != 'about' &&
                    scheme != 'javascript' &&
                    scheme != 'data' &&
                    scheme != 'blob') {
                  return NavigationActionPolicy.CANCEL;
                }

                final urlStr = uri.toString();
                // 1.5 内置指南页 / 测试基准页内部互跳拦截（避免系统加载不存在的磁盘 file:///test_page.html 导致白屏）
                final builtinAsset = BrowserView.resolveBuiltinAssetName(urlStr);
                if (builtinAsset != null) {
                  _loadBuiltinAssetByName(controller, builtinAsset);
                  return NavigationActionPolicy.CANCEL;
                }

                // 2. 拦截并触发文件下载
                if (_isDownloadableUrl(urlStr)) {
                  _triggerDownload(controller, urlStr);
                  return NavigationActionPolicy.CANCEL;
                }

                // 3. 拦截特定纯 HTTP 站点被内核自动升级为 HTTPS 导致的 403 错误
                final host = uri.host.toLowerCase();
                final needsHttpDowngrade = scheme == 'https' &&
                    (host == 'duobao.txsj.ink' ||
                        host.endsWith('.txsj.ink') ||
                        host == 'zqwan.cn' ||
                        host.endsWith('.zqwan.cn'));
                final resolvedUrl = needsHttpDowngrade
                    ? uri.replace(scheme: 'http').toString()
                    : urlStr;

                // 3.5 双屏起始页子 iframe 内触发的主动 JS 跳转（如 onclick="location.href=..."）提升到主窗口加载
                if (navigationAction.isForMainFrame == false &&
                    WelcomeManager.isWelcomeUrl(widget.tab.url) &&
                    (scheme == 'http' || scheme == 'https')) {
                  try {
                    final recentGesture = await controller.evaluateJavascript(
                      source:
                          "Boolean(window.__auokHasRecentUserGesture && window.__auokHasRecentUserGesture())",
                    );
                    if (recentGesture == true || recentGesture == 'true') {
                      controller.loadUrl(
                        urlRequest: URLRequest(url: WebUri(resolvedUrl)),
                      );
                      return NavigationActionPolicy.CANCEL;
                    }
                  } catch (_) {}
                }

                if (needsHttpDowngrade && navigationAction.isForMainFrame) {
                  controller.loadUrl(
                      urlRequest: URLRequest(url: WebUri(resolvedUrl)));
                  return NavigationActionPolicy.CANCEL;
                }
              }
              return NavigationActionPolicy.ALLOW;
            },
            onPermissionRequest: (controller, request) async {
              return PermissionResponse(
                resources: request.resources,
                action: PermissionResponseAction.GRANT,
              );
            },
            onReceivedHttpAuthRequest: (controller, challenge) async {
              if (widget.tab.hasProxy && widget.tab.proxyUsername.isNotEmpty) {
                return HttpAuthResponse(
                  username: widget.tab.proxyUsername,
                  password: widget.tab.proxyPassword,
                  permanentPersistence: false,
                  action: HttpAuthResponseAction.PROCEED,
                );
              }
              return HttpAuthResponse(
                action: HttpAuthResponseAction.CANCEL,
              );
            },
            onReceivedServerTrustAuthRequest: (controller, challenge) async {
              return ServerTrustAuthResponse(
                action: ServerTrustAuthResponseAction.PROCEED,
              );
            },
            onSafeBrowsingHit: (controller, url, threatType) async {
              return SafeBrowsingResponse(
                report: false,
                action: SafeBrowsingResponseAction.PROCEED,
              );
            },
            onJsBeforeUnload: (controller, jsBeforeUnloadRequest) async {
              return JsBeforeUnloadResponse(
                handledByClient: true,
                action: JsBeforeUnloadResponseAction.CONFIRM,
              );
            },
            onReceivedError: (controller, request, error) {
              if (request.isForMainFrame ?? false) {
                final assetName =
                    BrowserView.resolveBuiltinAssetName(request.url.toString());
                if (assetName != null) {
                  _loadBuiltinAssetByName(controller, assetName);
                  return;
                }
                widget.tab.markLoadStopped();
              }
            },
            onJsAlert: (controller, jsAlertRequest) async {
              await showDialog(
                context: context,
                builder: (context) => AlertDialog(
                  content: Text(jsAlertRequest.message ?? ''),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('确定'),
                    ),
                  ],
                ),
              );
              return JsAlertResponse(handledByClient: true);
            },
            onJsConfirm: (controller, jsConfirmRequest) async {
              final result = await showDialog<bool>(
                context: context,
                builder: (context) => AlertDialog(
                  content: Text(jsConfirmRequest.message ?? ''),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('取消'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('确定'),
                    ),
                  ],
                ),
              );
              return JsConfirmResponse(
                  handledByClient: true,
                  action: result == true
                      ? JsConfirmResponseAction.CONFIRM
                      : JsConfirmResponseAction.CANCEL);
            },
            onJsPrompt: (controller, jsPromptRequest) async {
              final result = await showDialog<String>(
                context: context,
                builder: (_) => _JsPromptDialog(
                  message: jsPromptRequest.message,
                  defaultValue: jsPromptRequest.defaultValue,
                ),
              );
              return JsPromptResponse(
                  handledByClient: true,
                  action: result != null
                      ? JsPromptResponseAction.CONFIRM
                      : JsPromptResponseAction.CANCEL,
                  value: result);
            },
            onDownloadStartRequest: (controller, downloadStartRequest) async {
              final url = downloadStartRequest.url.toString();
              final suggestedFilename = downloadStartRequest.suggestedFilename;
              final mimeType = downloadStartRequest.mimeType;

              _triggerDownload(
                controller,
                url,
                suggestedFilename: suggestedFilename,
                mimeType: mimeType,
              );
            },
                ),
              ),
            ),
          // 网页悬浮视频嗅探提示胶囊（仅非执行期且已嗅探到媒体链接时出现）
          if (widget.isActive &&
              !widget.tab.isExecutingScript &&
              widget.tab.detectedMediaUrls.isNotEmpty &&
              !_hideMediaFloatPill)
            Positioned(
              left: 12,
              bottom: 14,
              child: Material(
                color: Colors.transparent,
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xE61E2430),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: Colors.lightBlueAccent.withValues(alpha: 0.55),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.35),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      InkWell(
                        borderRadius: const BorderRadius.horizontal(
                            left: Radius.circular(999)),
                        onTap: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => PageInfoDialog(
                                title: widget.tab.title,
                                url: widget.tab.url,
                                controller: widget.tab.controller,
                                tab: widget.tab,
                                initialTabIndex: 2,
                              ),
                            ),
                          );
                        },
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 7, 8, 7),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.video_library_rounded,
                                  size: 16, color: Colors.lightBlueAccent),
                              const SizedBox(width: 6),
                              Text(
                                '发现媒体 (${widget.tab.detectedMediaUrls.length})',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      InkWell(
                        borderRadius: const BorderRadius.horizontal(
                            right: Radius.circular(999)),
                        onTap: () => setState(() => _hideMediaFloatPill = true),
                        child: const Padding(
                          padding: EdgeInsets.fromLTRB(4, 7, 10, 7),
                          child: Icon(Icons.close,
                              size: 14, color: Colors.white60),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 显示长按链接的操作菜单
  void _showLinkActionSheet(
      BuildContext parentContext, BrowserProvider browserProvider, String url) {
    final messenger = ScaffoldMessenger.of(parentContext);
    showModalBottomSheet(
      context: parentContext,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => Container(
        margin: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Colors.grey[900],
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // URL 预览
            Container(
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
              width: double.infinity,
              decoration: BoxDecoration(
                color: Colors.grey[800],
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(16)),
              ),
              child: Text(
                url,
                style: const TextStyle(color: Colors.white70, fontSize: 12),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
              ),
            ),
            const Divider(height: 1, color: Colors.grey),
            // 后台打开
            _buildLinkActionItem(
              sheetContext,
              '后台打开',
              Colors.white,
              () {
                Navigator.pop(sheetContext);
                browserProvider.addTab(initialUrl: url, switchToNewTab: false);
              },
            ),
            const Divider(height: 1, color: Colors.grey),
            // 新标签打开
            _buildLinkActionItem(
              sheetContext,
              '新标签打开',
              Colors.white,
              () {
                Navigator.pop(sheetContext);
                browserProvider.addTab(initialUrl: url, switchToNewTab: true);
              },
            ),
            const Divider(height: 1, color: Colors.grey),
            // 复制链接
            _buildLinkActionItem(
              sheetContext,
              '复制链接',
              Colors.white,
              () {
                Navigator.pop(sheetContext);
                Clipboard.setData(ClipboardData(text: url));
                messenger.showSnackBar(
                  const SnackBar(content: Text('链接已复制')),
                );
              },
            ),
            const Divider(height: 1, color: Colors.grey),
            // 下载链接目标
            _buildLinkActionItem(
              sheetContext,
              '下载目标文件',
              Colors.lightBlueAccent,
              () {
                Navigator.pop(sheetContext);
                if (widget.tab.controller != null) {
                  _triggerDownload(widget.tab.controller!, url);
                }
              },
            ),
            const Divider(height: 1, color: Colors.grey),
            // 取消
            _buildLinkActionItem(
              context,
              '取消',
              Colors.red,
              () => Navigator.pop(context),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _buildLinkActionItem(
      BuildContext context, String title, Color color, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 16),
        width: double.infinity,
        child: Text(
          title,
          style: TextStyle(color: color, fontSize: 18),
          textAlign: TextAlign.center,
        ),
      ),
    );
  }

  /// 校验 URL 是否指向常见下载文件或资源
  bool _isDownloadableUrl(String url) {
    try {
      final uri = Uri.parse(url);
      final path = uri.path.toLowerCase();
      const downloadExts = [
        '.apk', '.exe', '.msi', '.zip', '.rar', '.7z', '.tar', '.gz', '.bz2',
        '.dmg', '.pkg', '.iso', '.pdf', '.mp3', '.mp4', '.flv', '.mkv', '.avi',
        '.mov', '.docx', '.xlsx', '.pptx', '.torrent', '.deb', '.rpm', '.appx', '.msix'
      ];
      for (final ext in downloadExts) {
        if (path.endsWith(ext)) return true;
      }
      if (uri.queryParameters.containsKey('download') ||
          uri.queryParameters.containsKey('attachment')) {
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// 统一触发下载弹窗流程（自动提取并携带当前会话 Cookie 与 User-Agent）
  Future<void> _triggerDownload(
    InAppWebViewController controller,
    String url, {
    String? suggestedFilename,
    String? mimeType,
  }) async {
    String? userAgent;
    String? cookieString;
    try {
      final uaResult = await controller.evaluateJavascript(source: 'navigator.userAgent');
      if (uaResult != null) userAgent = uaResult.toString();
      final cookieManager = CookieManager.instance();
      final cookies = await cookieManager.getCookies(url: WebUri(url));
      if (cookies.isNotEmpty) {
        cookieString = cookies.map((c) => '${c.name}=${c.value}').join('; ');
      }
    } catch (_) {}

    if (mounted) {
      DownloadConfirmDialog.show(
        context,
        url: url,
        suggestedFilename: suggestedFilename,
        mimeType: mimeType,
        userAgent: userAgent,
        cookies: cookieString,
      );
    }
  }
}

/// JS prompt 弹窗（内部托管并安全释放 TextEditingController）
class _JsPromptDialog extends StatefulWidget {
  final String? message;
  final String? defaultValue;

  const _JsPromptDialog({this.message, this.defaultValue});

  @override
  State<_JsPromptDialog> createState() => _JsPromptDialogState();
}

class _JsPromptDialogState extends State<_JsPromptDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.defaultValue);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(hintText: widget.message),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('确定'),
        ),
      ],
    );
  }
}
