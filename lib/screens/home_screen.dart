import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:provider/provider.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../providers/browser_provider.dart';
import '../providers/download_provider.dart';
import '../providers/script_provider.dart';
import '../models/script.dart';
import '../models/browser_tab.dart';
import '../widgets/right_script_panel.dart';
import '../widgets/add_script_dialog.dart';
import '../widgets/global_settings_dialog.dart';
import '../widgets/browser_view.dart';
import '../widgets/download_manager_dialog.dart';

import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as path;
import 'package:file_picker/file_picker.dart';
import '../utils/file_manager.dart';

import 'package:permission_handler/permission_handler.dart';
import '../widgets/url_search_overlay.dart';
import '../widgets/long_screenshot_dialog.dart';
import '../widgets/page_info_dialog.dart';
import '../widgets/bottom_grid_menu.dart';
import '../widgets/bookmarks_history_dialog.dart';
import '../widgets/auto_refresh_dialog.dart';
import '../widgets/browser_settings_dialog.dart';
import '../widgets/window_settings_dialog.dart';
import '../widgets/script_recording_overlay.dart';
import '../widgets/cookie_manager_dialog.dart';
import '../widgets/floating_capsule.dart';
import '../widgets/splash_screen_view.dart';
import '../utils/welcome_manager.dart';
import '../services/app_update_service.dart';
import '../services/element_picker_service.dart';
import '../services/media_sniffer_service.dart';
import '../theme/app_dialog_theme.dart';
import '../widgets/update_check_dialog.dart';

class BrowserHomePage extends StatefulWidget {
  const BrowserHomePage({super.key});

  @override
  State<BrowserHomePage> createState() => _BrowserHomePageState();
}

class _BrowserHomePageState extends State<BrowserHomePage>
    with WidgetsBindingObserver {
  bool _isAppStarting = true;
  bool _showSplashOverlay = true;
  BrowserProvider? _observedBrowserProvider;
  Timer? _startupUpdateTimer;

  // 页内查找与网页元素拾取状态
  bool _isFindBarVisible = false;
  final TextEditingController _findController = TextEditingController();
  int _findTotal = 0;
  int _findCurrentIndex = 0;
  bool _isPickingElement = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initPermissions();
    _startAppInitFlow();
  }

  @override
  void dispose() {
    _observedBrowserProvider?.removeListener(_onProviderInitialized);
    _observedBrowserProvider = null;
    _startupUpdateTimer?.cancel();
    _startupUpdateTimer = null;
    ElementPickerService.onPicked = null;
    _findController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 仅在移动端切回前台时静默探测欢迎页，避免 PC 端每次鼠标点击/窗口焦点切换时意外刷新页面
    if (state == AppLifecycleState.resumed && !Platform.isWindows) {
      _silentlyRefreshWelcomeIfAvailable();
    }
  }

  /// 读取双屏起始页当前停留的屏索引（0: 第一屏，1: 第二屏）
  Future<int> _getCurrentWelcomePageIndex(
      InAppWebViewController? controller) async {
    if (controller == null) return 0;
    try {
      final res = await controller.evaluateJavascript(
        source:
            "window.__auokGetCurrentPage ? window.__auokGetCurrentPage() : 0",
      );
      if (res == 1 || res == '1') return 1;
      if (res is num && res.toInt() == 1) return 1;
    } catch (_) {}
    return 0;
  }

  /// 底部 AU 按钮统一响应：
  /// 1. 在欢迎页内：第一屏向右平滑切到第二屏，第二屏向左平滑切回第一屏；
  /// 2. 在外部网页/其他页面：直接回到离开欢迎页前停留的那一屏（首页或副页）。
  Future<void> _handleAuButtonPressed(BuildContext context) async {
    final browser = context.read<BrowserProvider>();
    final tab = browser.currentTab;
    final controller = tab?.controller;
    if (tab == null || controller == null) return;

    try {
      final toggled = await controller.evaluateJavascript(
        source:
            "(function(){ if (typeof window.__auokToggleWelcomePage === 'function') { return window.__auokToggleWelcomePage(); } return -1; })()",
      );
      if (toggled == 0 ||
          toggled == '0' ||
          (toggled is num && toggled.toInt() == 0)) {
        tab.lastWelcomePageIndex = 0;
        return;
      }
      if (toggled == 1 ||
          toggled == '1' ||
          (toggled is num && toggled.toInt() == 1)) {
        tab.lastWelcomePageIndex = 1;
        return;
      }
    } catch (_) {}

    final targetPage = tab.lastWelcomePageIndex == 1 ? 1 : 0;
    final content = await WelcomeManager.getWelcomeContent(
      initialPage: targetPage,
    );
    if (!mounted) return;
    tab.url = 'file:///welcome.html';
    tab.lastWelcomeLoadAt = DateTime.now();
    await controller.loadData(
      data: content,
      mimeType: 'text/html',
      encoding: 'utf-8',
      baseUrl: WebUri('file:///welcome.html'),
      historyUrl: WebUri('file:///welcome.html'),
    );
  }

  Future<void> _silentlyRefreshWelcomeIfAvailable() async {
    final browserProvider = context.read<BrowserProvider>();
    final fetched = await WelcomeManager.fetchLatestRemotePages(
      timeout: const Duration(seconds: 3),
    );
    if (fetched != null && fetched.changed && mounted) {
      for (final tab in List<BrowserTab>.from(browserProvider.tabs)) {
        if (!mounted) break;
        // 只有确实处于欢迎页且未在导航跳转中的标签才静默更新，杜绝在点击链接加载期间被误重载
        final isWelcome = tab.url == 'about:blank' ||
            tab.url.isEmpty ||
            WelcomeManager.isWelcomeUrl(tab.url);
        if (isWelcome && !tab.isLoading) {
          final pageIdx = await _getCurrentWelcomePageIndex(tab.controller);
          if (!mounted) break;
          final content = WelcomeManager.buildDualScreenHtml(
            fetched.page1,
            fetched.page2,
            initialPage: pageIdx,
          );
          tab.lastWelcomeLoadAt = DateTime.now();
          tab.controller?.loadData(
            data: content,
            mimeType: 'text/html',
            encoding: 'utf-8',
            baseUrl: WebUri('file:///welcome.html'),
            historyUrl: WebUri('file:///welcome.html'),
          );
        }
      }
    }
  }

  Future<void> _startAppInitFlow() async {
    final browserProvider = context.read<BrowserProvider>();
    final stopwatch = Stopwatch()..start();

    // 并发启动：1. 网络获取最新欢迎页（留出网络连接和权限弹窗时间）；2. Provider 初始化
    final waitWelcome = WelcomeManager.getWelcomeContent(
      remoteTimeout: const Duration(milliseconds: 2500),
    );

    if (browserProvider.isInitialized) {
      await _initTabs();
    } else {
      _observedBrowserProvider = browserProvider;
      browserProvider.addListener(_onProviderInitialized);
    }

    await waitWelcome;
    // 保证动效至少呈现 1100ms（入场动效周期），避免一闪而过的生硬感
    final elapsed = stopwatch.elapsedMilliseconds;
    if (elapsed < 1100) {
      await Future.delayed(Duration(milliseconds: 1100 - elapsed));
    }

    if (mounted) {
      setState(() {
        _isAppStarting = false;
      });
      _startupUpdateTimer?.cancel();
      _startupUpdateTimer = Timer(const Duration(milliseconds: 500), () {
        if (mounted) {
          _checkAppUpdateOnStartup();
        }
      });
    }
  }

  Future<void> _checkAppUpdateOnStartup({bool manual = false}) async {
    final result = await AppUpdateService.checkForUpdate(
      ignoreSkipped: manual,
    );
    if (!mounted) return;
    if (result != null) {
      await UpdateCheckDialog.show(context, result);
    } else if (manual) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('当前已是最新版本'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  void _onProviderInitialized() {
    if (!mounted) {
      _observedBrowserProvider?.removeListener(_onProviderInitialized);
      _observedBrowserProvider = null;
      return;
    }
    final browserProvider = _observedBrowserProvider ?? context.read<BrowserProvider>();
    if (browserProvider.isInitialized) {
      browserProvider.removeListener(_onProviderInitialized);
      _observedBrowserProvider = null;
      _initTabs();
    }
  }

  Future<void> _initPermissions() async {
    if (Platform.isAndroid) {
      await Permission.storage.request();
    }
  }

  Future<void> _initTabs() async {
    final browserProvider = context.read<BrowserProvider>();
    final scriptProvider = context.read<ScriptProvider>();

    // 全局设置事件驱动智能网页加载等待回调（优先绑定执行源 targetTab，避免多标签并发串台）
    scriptProvider.setWaitForPageLoadCallback((
        {targetTab,
        preNavToken,
        preUrl,
        preLoadStartEpoch,
        preLoadStopEpoch,
        probeWindowMs = 80}) async {
      final tab = targetTab ?? browserProvider.currentTab;
      if (tab == null) return;

      final isFastMode = tab.executionMode == '极速' ||
          (!tab.hasCustomExecutionConfig && scriptProvider.isFastMode);
      const int timeoutMs = 30000;
      final stopwatch = Stopwatch()..start();

      // 1. 导航启动探测阶段：
      // 优先通过事件计数器(loadStartEpoch/loadStopEpoch)和 tab.isLoading 瞬间判定；
      // 显式导航/点击跳转按 probeWindowMs 窗口监听 onLoadStart 事件，一旦触发 0ms 立即唤醒。
      bool hasNavStarted = tab.isLoading ||
          (preLoadStartEpoch != null && tab.loadStartEpoch > preLoadStartEpoch) ||
          (preLoadStopEpoch != null && tab.loadStopEpoch > preLoadStopEpoch);

      if (!hasNavStarted && (preNavToken != null || probeWindowMs > 80)) {
        final int probeMaxMs = isFastMode ? (probeWindowMs > 120 ? 120 : probeWindowMs) : probeWindowMs;
        // 先通过事件信号零轮询等待 onLoadStart 触发，避免一上来连发多次原生 IPC
        if (probeMaxMs > 40) {
          hasNavStarted = await tab.waitForLoadStartEvent(
            timeout: Duration(milliseconds: probeMaxMs < 40 ? probeMaxMs : 40),
          );
          if (!hasNavStarted &&
              (tab.isLoading ||
                  (preLoadStartEpoch != null &&
                      tab.loadStartEpoch > preLoadStartEpoch) ||
                  (preLoadStopEpoch != null &&
                      tab.loadStopEpoch > preLoadStopEpoch))) {
            hasNavStarted = true;
          }
        }
        while (!hasNavStarted && stopwatch.elapsedMilliseconds < probeMaxMs) {
          if (tab.isLoading ||
              (preLoadStartEpoch != null &&
                  tab.loadStartEpoch > preLoadStartEpoch) ||
              (preLoadStopEpoch != null &&
                  tab.loadStopEpoch > preLoadStopEpoch)) {
            hasNavStarted = true;
            break;
          }

          final curCtrl = tab.controller;
          if (curCtrl != null) {
            try {
              if (await curCtrl.isLoading()) {
                hasNavStarted = true;
                break;
              }
              if (preUrl != null && preUrl.isNotEmpty) {
                final curUrl = (await curCtrl.getUrl())?.toString();
                if (curUrl != null && curUrl.isNotEmpty && curUrl != preUrl) {
                  hasNavStarted = true;
                  break;
                }
              }
              final token = await curCtrl.evaluateJavascript(
                source: 'window.__auok_nav_mark',
              );
              if (token == null || token.toString() != preNavToken) {
                hasNavStarted = true;
                break;
              }
            } catch (_) {}
          }

          final remainMs = probeMaxMs - stopwatch.elapsedMilliseconds;
          if (remainMs <= 0) break;
          await tab.waitForLoadStartEvent(
            timeout: Duration(milliseconds: remainMs < 40 ? remainMs : 40),
          );
        }
      }

      // 2. 加载等待阶段：事件驱动 0ms 瞬间唤醒，辅以原生状态兜底确认
      if (!isFastMode && tab.isLoading) {
        final remainMs = timeoutMs - stopwatch.elapsedMilliseconds;
        if (remainMs > 0) {
          await tab.waitForLoadStopEvent(
            timeout: Duration(milliseconds: remainMs),
          );
        }
      }

      if (tab.controller != null) {
        final alreadyStoppedByEvent = isFastMode || (hasNavStarted && preLoadStopEpoch != null && tab.loadStopEpoch > preLoadStopEpoch && !tab.isLoading);
        while (!alreadyStoppedByEvent && stopwatch.elapsedMilliseconds < timeoutMs) {
          if (!isFastMode && tab.isLoading) {
            final remainMs = timeoutMs - stopwatch.elapsedMilliseconds;
            if (remainMs <= 0) break;
            await tab.waitForLoadStopEvent(
              timeout: Duration(milliseconds: remainMs),
            );
          }
          bool currentlyLoading = false;
          try {
            currentlyLoading = await (tab.controller?.isLoading() ?? Future.value(false));
          } catch (_) {}
          if (!currentlyLoading) break;
          await Future.delayed(Duration(milliseconds: isFastMode ? 10 : 15));
        }
      }

      // 3. DOM 与首屏渲染就绪阶段：单次 IPC 检查 readyState、主体渲染内容与旧页面标记销毁状态
      // 新页面就绪且 DOM 已挂载内容后 0ms 直接放行；若尚为空壳骨架屏则短窗等待渲染完成
      if (tab.controller != null && stopwatch.elapsedMilliseconds < timeoutMs) {
        int domCheckCount = 0;
        final maxDomChecks = isFastMode ? 300 : 100; // 极速/稳定检查次数上限
        int readyButEmptyCount = 0;
        const maxEmptyDomChecks = 25; // readyState=complete 但 body 仍为空时最多等待 ~375ms 等待首屏渲染

        while (domCheckCount < maxDomChecks) {
          // 若期间触发了重定向或二次加载，继续事件驱动等待加载结束
          if (!isFastMode && tab.isLoading) {
            final remainMs = timeoutMs - stopwatch.elapsedMilliseconds;
            if (remainMs <= 0) break;
            await tab.waitForLoadStopEvent(
              timeout: Duration(milliseconds: remainMs),
            );
          }
          final activeCtrl = tab.controller;
          if (activeCtrl == null) break;
          try {
            final res = await activeCtrl.evaluateJavascript(
              source:
                  (isFastMode || (tab.loadStopEpoch > (preLoadStopEpoch ?? -1) && !tab.isLoading))
                      ? '(function(){var r=(document.readyState==="complete"||document.readyState==="interactive")?"1":"0";var c=(document.body&&(document.body.children.length>0||(document.body.textContent||"").trim().length>0))?"1":"0";return r+":"+c+":"+(window.__auok_nav_mark||"");})()'
                      : '(function(){var r=document.readyState==="complete"?"1":"0";var c=(document.body&&(document.body.children.length>0||(document.body.textContent||"").trim().length>0))?"1":"0";return r+":"+c+":"+(window.__auok_nav_mark||"");})()',
            );
            final str = res?.toString() ?? '';
            final firstColon = str.indexOf(':');
            final secondColon =
                firstColon != -1 ? str.indexOf(':', firstColon + 1) : -1;
            if (firstColon != -1 && secondColon != -1) {
              final ready = str.substring(0, firstColon) == '1';
              final hasContent =
                  str.substring(firstColon + 1, secondColon) == '1';
              final mark = str.substring(secondColon + 1);
              final markChanged = !hasNavStarted ||
                  preNavToken == null ||
                  mark != preNavToken;
              if (ready && markChanged) {
                if (hasContent || readyButEmptyCount >= maxEmptyDomChecks) {
                  break;
                }
                readyButEmptyCount++;
              }
            }
          } catch (_) {}
          await Future.delayed(Duration(milliseconds: isFastMode ? 10 : 15));
          domCheckCount++;
        }
      }
    });

    if (browserProvider.tabs.isEmpty) {
      await _addNewTab();
    }
  }

  Future<void> _addNewTab({String? initialUrl, String? initialTitle}) async {
    final browserProvider = context.read<BrowserProvider>();

    await browserProvider.addTab(
        initialUrl: initialUrl ?? '', initialTitle: initialTitle);
  }

  /// 统一网页后退处理
  Future<void> _handleGoBack(
      BrowserProvider browserProvider, ScriptProvider scriptProvider) async {
    final currentTab = browserProvider.currentTab;
    if (currentTab == null || !currentTab.canGoBack) return;

    if (scriptProvider.isRecording) {
      scriptProvider.recordAction('网页后退');
    }

    try {
      await currentTab.controller?.goBack();
    } catch (_) {}

    _syncTabNavigationState(currentTab, browserProvider);
  }

  /// 统一网页前进处理
  Future<void> _handleGoForward(
      BrowserProvider browserProvider, ScriptProvider scriptProvider) async {
    final currentTab = browserProvider.currentTab;
    if (currentTab == null || !currentTab.canGoForward) return;

    if (scriptProvider.isRecording) {
      scriptProvider.recordAction('网页前进');
    }

    try {
      await currentTab.controller?.goForward();
    } catch (_) {}

    _syncTabNavigationState(currentTab, browserProvider);
  }

  /// 后退/前进后主动同步 Tab 导航状态、URL 与标题
  void _syncTabNavigationState(
      BrowserTab tab, BrowserProvider browserProvider) {
    final controller = tab.controller;
    if (controller == null) return;

    // 分别在 80ms 和 320ms 主动轮询两次，确保即使没有触发 onLoadStop 也能秒级同步状态
    for (final delay in [80, 320]) {
      Future.delayed(Duration(milliseconds: delay), () async {
        if (!mounted) return;
        final index = browserProvider.tabs.indexOf(tab);
        if (index == -1) return;

        try {
          final canBack = await controller.canGoBack();
          final canForward = await controller.canGoForward();
          browserProvider.updateTabNavigationState(index, canBack, canForward);

          final curUri = await controller.getUrl();
          if (curUri != null) {
            final curUrl = curUri.toString();
            tab.url = curUrl;

            if (curUrl.endsWith('welcome.html') ||
                curUrl == 'file:///welcome.html') {
              browserProvider.updateTabInfo(index, curUrl, '欢迎使用');
            } else {
              String? title;
              if (Platform.isWindows) {
                final res = await controller.evaluateJavascript(
                    source: "document.title");
                title = res?.toString();
              } else {
                title = await controller.getTitle();
              }
              if (title != null && title.isNotEmpty) {
                browserProvider.updateTabInfo(index, curUrl, title);
              } else {
                browserProvider.updateTabInfo(index, curUrl, tab.title);
              }
            }
          }
        } catch (_) {}
      });
    }
  }

  /// 长按后退/前进按钮弹出历史记录菜单
  Future<void> _showBackForwardHistoryMenu(
      BuildContext context, BrowserTab tab, bool isBack) async {
    final controller = tab.controller;
    if (controller == null) return;
    final bp = Provider.of<BrowserProvider>(context, listen: false);

    try {
      final history = await controller.getCopyBackForwardList();
      if (history == null ||
          history.list == null ||
          history.currentIndex == null) {
        return;
      }

      final currentIndex = history.currentIndex!;
      final list = history.list!;

      List<WebHistoryItem> items = [];
      if (isBack) {
        // 后退历史：0 到 currentIndex - 1，倒序（最近的在前）
        if (currentIndex > 0) {
          items = list.sublist(0, currentIndex).reversed.toList();
        }
      } else {
        // 前进历史：currentIndex + 1 到 list.length
        if (currentIndex < list.length - 1) {
          items = list.sublist(currentIndex + 1);
        }
      }

      if (items.isEmpty || !context.mounted) return;

      showModalBottomSheet(
        context: context,
        backgroundColor: const Color(0xFF2A2A2A),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        builder: (ctx) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 8),
                    child: Text(
                      isBack ? '后退历史记录' : '前进历史记录',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const Divider(color: Colors.white24, height: 1),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(context).size.height * 0.4,
                    ),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: items.length,
                      itemBuilder: (ctx, i) {
                        final item = items[i];
                        final title = (item.title != null && item.title!.isNotEmpty)
                            ? item.title!
                            : (item.url?.toString() ?? '无标题');
                        final url = item.url?.toString() ?? '';

                        return ListTile(
                          dense: true,
                          leading: Icon(
                            isBack ? Icons.history : Icons.redo,
                            color: Colors.blueAccent,
                            size: 18,
                          ),
                          title: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13),
                          ),
                          subtitle: Text(
                            url,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white54, fontSize: 11),
                          ),
                          onTap: () async {
                            Navigator.pop(ctx);
                            try {
                              await controller.goTo(historyItem: item);
                              _syncTabNavigationState(tab, bp);
                            } catch (_) {}
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    } catch (_) {}
  }

  DateTime? _lastBackPressTime;

  void _openInPageFindBar() {
    final bp = context.read<BrowserProvider>();
    if (bp.currentTab?.controller == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前页面暂不支持查找')),
      );
      return;
    }
    setState(() => _isFindBarVisible = true);
    if (_findController.text.trim().isNotEmpty) {
      _runInPageFind(_findController.text);
    }
  }

  Future<void> _closeInPageFindBar() async {
    final ctrl = context.read<BrowserProvider>().currentTab?.controller;
    if (ctrl != null) {
      await InPageFindService.clearHighlights(ctrl);
    }
    if (mounted) {
      setState(() {
        _isFindBarVisible = false;
        _findTotal = 0;
        _findCurrentIndex = 0;
      });
    }
  }

  Future<void> _runInPageFind(String query) async {
    final ctrl = context.read<BrowserProvider>().currentTab?.controller;
    if (ctrl == null) return;
    final res = await InPageFindService.findAll(ctrl, query);
    if (mounted) {
      setState(() {
        _findTotal = res.total;
        _findCurrentIndex = res.currentIndex;
      });
    }
  }

  Future<void> _stepInPageFind({required bool forward}) async {
    final ctrl = context.read<BrowserProvider>().currentTab?.controller;
    if (ctrl == null) return;
    final res = await InPageFindService.stepMatch(ctrl, forward: forward);
    if (mounted) {
      setState(() {
        _findTotal = res.total;
        _findCurrentIndex = res.currentIndex;
      });
    }
  }

  Future<void> _startElementPickerMode() async {
    final bp = context.read<BrowserProvider>();
    final ctrl = bp.currentTab?.controller;
    if (ctrl == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前页面未就绪，暂无法拾取元素')),
      );
      return;
    }
    bp.closeScriptPanel();
    ElementPickerService.onPicked = (pickedTab, info) {
      if (mounted) {
        _handlePickedElement(pickedTab, info);
      }
    };
    final ok = await ElementPickerService.startPicker(ctrl);
    if (mounted) {
      if (ok) {
        setState(() => _isPickingElement = true);
      } else {
        ElementPickerService.onPicked = null;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未能启动网页元素拾取器')),
        );
      }
    }
  }

  Future<void> _cancelElementPickerMode() async {
    ElementPickerService.onPicked = null;
    final ctrl = context.read<BrowserProvider>().currentTab?.controller;
    if (ctrl != null) {
      await ElementPickerService.stopPicker(ctrl);
    }
    if (mounted) {
      setState(() => _isPickingElement = false);
    }
  }

  Future<void> _handlePickedElement(
    BrowserTab pickedTab,
    PickedElementInfo info,
  ) async {
    ElementPickerService.onPicked = null;
    if (mounted) {
      setState(() => _isPickingElement = false);
    }
    if (!mounted) return;

    final theme = AppDialogTheme.of(
      context,
      isDarkOverride: context.read<BrowserProvider>().isDarkMode,
    );
    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: theme.surfaceBg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppDialogTheme.dialogRadius),
          side: BorderSide(color: theme.borderColor),
        ),
        title: Row(
          children: [
            Icon(Icons.my_location_rounded, color: theme.accent, size: 20),
            const SizedBox(width: 8),
            Text(
              '已拾取网页元素',
              style: TextStyle(
                color: theme.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '标签: <${info.tagName}>',
                style: TextStyle(color: theme.textSecondary, fontSize: 12),
              ),
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: theme.inputBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: theme.borderColor),
                ),
                child: SelectableText(
                  info.selector,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              if (info.text.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  '元素文本: ${info.text}',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: theme.textSecondary, fontSize: 12.5),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: info.selector));
              Navigator.pop(dialogCtx);
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('已复制 CSS 选择器')),
              );
            },
            child: const Text('复制选择器'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(dialogCtx);
              final sp = context.read<ScriptProvider>();
              if (sp.isExecuting) return;
              final preset = Script(
                type: '点击文字',
                params: {
                  '点击文本': info.text.isNotEmpty ? info.text : info.selector,
                  '完全匹配': false,
                },
              );
              final res = await showDialog<Script>(
                context: context,
                builder: (_) => AddScriptDialog(script: preset),
              );
              if (res != null && mounted && !sp.isExecuting) {
                sp.addScript(res);
              }
            },
            child: const Text('创建点击脚本'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: theme.accent,
              foregroundColor: Colors.white,
            ),
            onPressed: () async {
              Navigator.pop(dialogCtx);
              final sp = context.read<ScriptProvider>();
              if (sp.isExecuting) return;
              final preset = Script(
                type: '提取文字',
                params: {
                  '提取方式': '元素选择器',
                  'CSS选择器': info.selector,
                  '属性': 'text',
                },
              );
              final res = await showDialog<Script>(
                context: context,
                builder: (_) => AddScriptDialog(script: preset),
              );
              if (res != null && mounted && !sp.isExecuting) {
                sp.addScript(res);
              }
            },
            child: const Text('创建提取脚本'),
          ),
        ],
      ),
    );
  }

  Widget _buildInPageFindBar() {
    final isDark = context.select<BrowserProvider, bool>((p) => p.isDarkMode);
    final theme = AppDialogTheme.of(context, isDarkOverride: isDark);
    return Positioned(
      top: 8,
      right: 12,
      left: 12,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Material(
            elevation: 8,
            color: theme.surfaceBg,
            borderRadius: BorderRadius.circular(12),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: theme.borderColor),
              ),
              child: Row(
                children: [
                  Icon(Icons.search, size: 18, color: theme.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: TextField(
                      controller: _findController,
                      autofocus: true,
                      style: TextStyle(color: theme.textPrimary, fontSize: 13.5),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '在当前网页中查找...',
                        hintStyle:
                            TextStyle(color: theme.textSecondary, fontSize: 13),
                        border: InputBorder.none,
                      ),
                      onChanged: _runInPageFind,
                      onSubmitted: (_) => _stepInPageFind(forward: true),
                    ),
                  ),
                  Text(
                    _findTotal == 0
                        ? '0/0'
                        : '$_findCurrentIndex/$_findTotal',
                    style: TextStyle(
                      color: theme.textSecondary,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  IconButton(
                    tooltip: '上一个',
                    icon: Icon(Icons.keyboard_arrow_up,
                        size: 20, color: theme.textPrimary),
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    onPressed: _findTotal == 0
                        ? null
                        : () => _stepInPageFind(forward: false),
                  ),
                  IconButton(
                    tooltip: '下一个',
                    icon: Icon(Icons.keyboard_arrow_down,
                        size: 20, color: theme.textPrimary),
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    onPressed: _findTotal == 0
                        ? null
                        : () => _stepInPageFind(forward: true),
                  ),
                  IconButton(
                    tooltip: '关闭查找',
                    icon: Icon(Icons.close, size: 18, color: theme.textSecondary),
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    onPressed: _closeInPageFindBar,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildElementPickerBanner() {
    return Positioned(
      top: 10,
      left: 16,
      right: 16,
      child: Center(
        child: Material(
          elevation: 8,
          color: const Color(0xFF1565C0),
          borderRadius: BorderRadius.circular(999),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.my_location_rounded,
                    color: Colors.white, size: 16),
                const SizedBox(width: 8),
                const Flexible(
                  child: Text(
                    '元素拾取中：点击网页任意位置获取选择器',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 10),
                InkWell(
                  onTap: _cancelElementPickerMode,
                  borderRadius: BorderRadius.circular(999),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: const Text(
                      '取消',
                      style: TextStyle(color: Colors.white, fontSize: 11.5),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGroupActionChip({
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: color.withValues(alpha: 0.40), width: 0.9),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 13.5, color: color),
              const SizedBox(width: 3),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.sizeOf(context).width;
    // 脚本面板宽度优化：占屏幕约 40%，避免遮挡过多网页内容，方便查看与复制文本
    final panelWidth = (screenWidth * 0.40).clamp(155.0, 320.0);

    // 仅在活动标签或 URL 变更时同步 ScriptProvider 与地址栏文本，避免 Root 级 Consumer3 全页高频重建
    return Selector<BrowserProvider, ({BrowserTab? tab, String url})>(
      selector: (_, bp) => (tab: bp.currentTab, url: bp.currentTab?.url ?? ''),
      builder: (context, activeState, child) {
        final scriptProvider = context.read<ScriptProvider>();
        if (scriptProvider.currentTab != activeState.tab) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              scriptProvider.setCurrentTab(activeState.tab);
            }
          });
        }
        return child!;
      },
      child: Stack(
        children: [
          CallbackShortcuts(
            bindings: {
              // Ctrl+R 或 F5: 刷新当前标签页
              const SingleActivator(LogicalKeyboardKey.keyR, control: true):
                  () {
                context
                    .read<BrowserProvider>()
                    .currentTab
                    ?.controller
                    ?.reload();
              },
              const SingleActivator(LogicalKeyboardKey.f5): () {
                context
                    .read<BrowserProvider>()
                    .currentTab
                    ?.controller
                    ?.reload();
              },
              // Ctrl+T: 新建标签页
              const SingleActivator(LogicalKeyboardKey.keyT, control: true):
                  () {
                _addNewTab();
              },
              // Ctrl+W: 关闭当前标签页
              const SingleActivator(LogicalKeyboardKey.keyW, control: true):
                  () {
                final bp = context.read<BrowserProvider>();
                if (bp.tabs.length > 1) {
                  bp.removeTab(bp.currentIndex);
                }
              },
              // Ctrl+F: 页内查找
              const SingleActivator(LogicalKeyboardKey.keyF, control: true):
                  () {
                _openInPageFindBar();
              },
              // Alt+Left: 网页后退
              const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true):
                  () {
                _handleGoBack(
                  context.read<BrowserProvider>(),
                  context.read<ScriptProvider>(),
                );
              },
              // Alt+Right: 网页前进
              const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true):
                  () {
                _handleGoForward(
                  context.read<BrowserProvider>(),
                  context.read<ScriptProvider>(),
                );
              },
            },
            child: PopScope(
              canPop: false,
              onPopInvokedWithResult: (didPop, result) async {
                if (didPop) return;
                final browserProvider = context.read<BrowserProvider>();
                final scriptProvider = context.read<ScriptProvider>();

                // 1. 如果脚本侧边栏处于展开状态，优先收起
                if (browserProvider.isScriptPanelExpanded) {
                  browserProvider.toggleScriptPanel();
                  return;
                }

                // 2. 如果当前网页可以后退，执行后退
                final currentTab = browserProvider.currentTab;
                if (currentTab != null && currentTab.canGoBack) {
                  await _handleGoBack(browserProvider, scriptProvider);
                  return;
                }

                // 3. 双击退出防误触
                final now = DateTime.now();
                if (_lastBackPressTime == null ||
                    now.difference(_lastBackPressTime!) >
                        const Duration(seconds: 2)) {
                  _lastBackPressTime = now;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(scriptProvider.isExecuting
                          ? '脚本正在运行中，再次按下返回键将退出应用'
                          : '再次按下返回键退出应用'),
                      duration: const Duration(seconds: 2),
                    ),
                  );
                  return;
                }

                // 退出应用
                SystemNavigator.pop();
              },
              child: Listener(
                onPointerDown: (event) {
                  // 监听鼠标侧键：键 4 为后退，键 5 为前进
                  if (event.buttons == kBackMouseButton) {
                    _handleGoBack(
                      context.read<BrowserProvider>(),
                      context.read<ScriptProvider>(),
                    );
                  } else if (event.buttons == kForwardMouseButton) {
                    _handleGoForward(
                      context.read<BrowserProvider>(),
                      context.read<ScriptProvider>(),
                    );
                  }
                },
                child: Scaffold(
                  backgroundColor: Theme.of(context).scaffoldBackgroundColor,
                  appBar: AppBar(
                    backgroundColor:
                        Theme.of(context).appBarTheme.backgroundColor,
                    elevation: 0,
                    toolbarHeight: 48, // 紧凑型高屏占比工具栏
                    titleSpacing:
                        0, // Remove default spacing to control layout manually
                    title: Row(
                      children: [
                        const SizedBox(width: 8), // 紧凑型左侧间距
                        Expanded(
                          child: Container(
                            height: 36,
                            margin: const EdgeInsets.symmetric(vertical: 4),
                            padding: const EdgeInsets.symmetric(horizontal: 2),
                            decoration: BoxDecoration(
                              color: Colors.grey[700],
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: Colors.grey[600]!,
                                width: 1,
                              ),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                // 局部刷新地址栏书签状态与标题，不随脚本执行或后台标签更新重绘
                                Expanded(
                                  child: Selector<
                                      BrowserProvider,
                                      ({
                                        bool hasTab,
                                        String url,
                                        String title,
                                        int index,
                                        bool isBookmarked,
                                        bool isNoImage,
                                        bool hasProxy,
                                        bool isMuted,
                                        bool hasSchedule
                                      })>(
                                    selector: (_, bp) {
                                      final tab = bp.currentTab;
                                      final url = tab?.url ?? '';
                                      return (
                                        hasTab: tab != null,
                                        url: url,
                                        title: tab?.title ?? '',
                                        index: bp.currentIndex,
                                        isBookmarked:
                                            tab != null && bp.isBookmarked(url),
                                        isNoImage: bp.isNoImageForTab(tab),
                                        hasProxy: tab?.hasProxy ?? false,
                                        isMuted: bp.isMutedForTab(tab),
                                        hasSchedule:
                                            tab?.hasActiveSchedule ?? false,
                                      );
                                    },
                                    builder: (context, addrState, _) {
                                      final isWelcomePage =
                                          addrState.url == 'about:blank' ||
                                              addrState.url ==
                                                  'file:///welcome.html' ||
                                              addrState.url
                                                  .endsWith('welcome.html');
                                      final canBookmark = addrState.hasTab &&
                                          addrState.url != 'about:blank' &&
                                          !addrState.url
                                              .endsWith('welcome.html') &&
                                          !addrState.url.startsWith('file://');

                                      return Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.center,
                                        children: [
                                          // Bookmark button
                                          IconButton(
                                            padding: EdgeInsets.zero,
                                            constraints: const BoxConstraints(
                                                minWidth: 32, minHeight: 32),
                                            icon: Icon(
                                              addrState.isBookmarked
                                                  ? Icons.star
                                                  : Icons.star_border,
                                              color: addrState.isBookmarked
                                                  ? Colors.amber
                                                  : Colors.white,
                                              size: 20,
                                            ),
                                            onPressed: canBookmark
                                                ? () {
                                                    final bp = context
                                                        .read<BrowserProvider>();
                                                    final tab = bp.currentTab;
                                                    if (tab == null) return;
                                                    bp.toggleBookmark(
                                                      tab.url,
                                                      tab.title,
                                                    );
                                                    ScaffoldMessenger.of(
                                                            context)
                                                        .showSnackBar(
                                                      SnackBar(
                                                        content: Text(bp
                                                                .isBookmarked(
                                                                    tab.url)
                                                            ? '已添加书签'
                                                            : '已移除书签'),
                                                        duration: const Duration(
                                                            seconds: 1),
                                                      ),
                                                    );
                                                  }
                                                : null,
                                          ),

                                          // Vertical Divider
                                          Container(
                                            height: 18,
                                            width: 1,
                                            color: Colors.white38,
                                            margin: const EdgeInsets.symmetric(
                                                horizontal: 2),
                                          ),

                                          // URL GestureDetector
                                          Expanded(
                                            child: GestureDetector(
                                              behavior: HitTestBehavior.opaque,
                                              onTap: () {
                                                final bp = context
                                                    .read<BrowserProvider>();
                                                final sp = context
                                                    .read<ScriptProvider>();
                                                final targetTab = bp.currentTab;
                                                if (targetTab != null) {
                                                  Navigator.push(
                                                    context,
                                                    PageRouteBuilder(
                                                      opaque: true,
                                                      transitionDuration:
                                                          const Duration(
                                                              milliseconds:
                                                                  120),
                                                      reverseTransitionDuration:
                                                          const Duration(
                                                              milliseconds:
                                                                  100),
                                                      transitionsBuilder:
                                                          (context,
                                                              animation,
                                                              secondaryAnimation,
                                                              child) {
                                                        return FadeTransition(
                                                          opacity: animation,
                                                          child: child,
                                                        );
                                                      },
                                                      pageBuilder: (context,
                                                              animation,
                                                              secondaryAnimation) =>
                                                          UrlSearchOverlay(
                                                        initialUrl: isWelcomePage
                                                            ? ''
                                                            : targetTab.url,
                                                        onSubmitted:
                                                            (value) async {
                                                          if (value
                                                              .trim()
                                                              .isNotEmpty) {
                                                            String url =
                                                                value.trim();
                                                            if (url ==
                                                                    'welcome.html' ||
                                                                url ==
                                                                    'welcome_2.html') {
                                                              final welcomeContent =
                                                                  await WelcomeManager.getWelcomeContent(
                                                                      forceRefresh:
                                                                          true,
                                                                      initialPage:
                                                                          url == 'welcome_2.html'
                                                                              ? 1
                                                                              : 0);
                                                              await targetTab
                                                                  .controller
                                                                  ?.loadData(
                                                                      data:
                                                                          welcomeContent,
                                                                      baseUrl: WebUri(
                                                                          'file:///welcome.html'),
                                                                      mimeType:
                                                                          'text/html',
                                                                      encoding:
                                                                          'utf-8');
                                                            } else if (url ==
                                                                    'guide.html' ||
                                                                url ==
                                                                    'about:guide') {
                                                              final content =
                                                                  await rootBundle
                                                                      .loadString(
                                                                          'assets/guide.html');
                                                              targetTab.url =
                                                                  'file:///guide.html';
                                                              targetTab.title =
                                                                  'Auok 浏览器 - 脚本使用教程';
                                                              final idx = bp.tabs
                                                                  .indexOf(
                                                                      targetTab);
                                                              if (idx != -1) {
                                                                bp.updateTabInfo(
                                                                    idx,
                                                                    targetTab.url,
                                                                    targetTab
                                                                        .title);
                                                              }
                                                              await targetTab
                                                                  .controller
                                                                  ?.loadData(
                                                                      data:
                                                                          content,
                                                                      mimeType:
                                                                          'text/html',
                                                                      encoding:
                                                                          'utf-8',
                                                                      baseUrl:
                                                                          WebUri(
                                                                              'file:///guide.html'),
                                                                      historyUrl:
                                                                          WebUri(
                                                                              'file:///guide.html'));
                                                            } else if (url ==
                                                                    'test_page.html' ||
                                                                url ==
                                                                    'test.html' ||
                                                                url ==
                                                                    'about:test') {
                                                              final content =
                                                                  await rootBundle
                                                                      .loadString(
                                                                          'assets/test_page.html');
                                                              targetTab.url =
                                                                  'file:///test_page.html';
                                                              targetTab.title =
                                                                  'Auok 脚本引擎全功能交互式测试基准页';
                                                              final idx = bp.tabs
                                                                  .indexOf(
                                                                      targetTab);
                                                              if (idx != -1) {
                                                                bp.updateTabInfo(
                                                                    idx,
                                                                    targetTab.url,
                                                                    targetTab
                                                                        .title);
                                                              }
                                                              await targetTab
                                                                  .controller
                                                                  ?.loadData(
                                                                      data:
                                                                          content,
                                                                      mimeType:
                                                                          'text/html',
                                                                      encoding:
                                                                          'utf-8',
                                                                      baseUrl:
                                                                          WebUri(
                                                                              'file:///test_page.html'),
                                                                      historyUrl:
                                                                          WebUri(
                                                                              'file:///test_page.html'));
                                                            } else {
                                                              if (!url.startsWith(
                                                                      'http://') &&
                                                                  !url.startsWith(
                                                                      'https://') &&
                                                                  !url.startsWith(
                                                                      'file://')) {
                                                                if (url.contains(
                                                                    '.')) {
                                                                  url =
                                                                      'http://$url';
                                                                } else {
                                                                  // Search Engine Logic
                                                                  final engine =
                                                                      bp.searchEngine;
                                                                  if (engine ==
                                                                      'Bing') {
                                                                    url =
                                                                        'https://www.bing.com/search?q=$url';
                                                                  } else if (engine ==
                                                                      'Google') {
                                                                    url =
                                                                        'https://www.google.com/search?q=$url';
                                                                  } else {
                                                                    // Default to Baidu
                                                                    url =
                                                                        'https://www.baidu.com/s?wd=$url';
                                                                  }
                                                                }
                                                              }

                                                              // Record navigation for real URLs
                                                              if (sp.isRecording &&
                                                                  (value
                                                                          .trim()
                                                                          .startsWith(
                                                                              'http://') ||
                                                                      value
                                                                          .trim()
                                                                          .startsWith(
                                                                              'https://') ||
                                                                      value
                                                                          .trim()
                                                                          .contains(
                                                                              '.'))) {
                                                                sp.recordAction(
                                                                    '进入网址',
                                                                    url);
                                                              }

                                                              await targetTab
                                                                  .controller
                                                                  ?.loadUrl(
                                                                      urlRequest:
                                                                          URLRequest(
                                                                              url: WebUri(url)));
                                                            }
                                                          }
                                                        },
                                                      ),
                                                    ),
                                                  );
                                                }
                                              },
                                              child: Container(
                                                color: Colors.transparent,
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                        horizontal: 6),
                                                alignment: Alignment.centerLeft,
                                                child: Text(
                                                  isWelcomePage
                                                      ? 'Auok浏览器'
                                                      : '${addrState.index + 1}. ${addrState.title.isEmpty ? '无标题' : addrState.title}',
                                                  style: const TextStyle(
                                                      color: Colors.white,
                                                      fontSize: 14.5),
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                              ),
                                            ),
                                          ),
                                          if (addrState.isNoImage) ...[
                                            const SizedBox(width: 4),
                                            AppDialogTheme.buildMiniCapsule(
                                              label: '无图',
                                              color: Colors.orangeAccent,
                                              onTap: () => _showEditTabDialog(
                                                context,
                                                context.read<BrowserProvider>(),
                                                addrState.index,
                                              ),
                                            ),
                                          ],
                                          if (addrState.hasProxy) ...[
                                            const SizedBox(width: 4),
                                            AppDialogTheme.buildMiniCapsule(
                                              label: '代理',
                                              color: Colors.cyanAccent,
                                              onTap: () => _showEditTabDialog(
                                                context,
                                                context.read<BrowserProvider>(),
                                                addrState.index,
                                              ),
                                            ),
                                          ],
                                          if (addrState.isMuted) ...[
                                            const SizedBox(width: 4),
                                            AppDialogTheme.buildMiniCapsule(
                                              label: '静音',
                                              color: Colors.purpleAccent,
                                              onTap: () => _showEditTabDialog(
                                                context,
                                                context.read<BrowserProvider>(),
                                                addrState.index,
                                              ),
                                            ),
                                          ],
                                          if (addrState.hasSchedule) ...[
                                            const SizedBox(width: 4),
                                            AppDialogTheme.buildMiniCapsule(
                                              label: '定时',
                                              color: Colors.lightGreenAccent,
                                              onTap: () => _showEditTabDialog(
                                                context,
                                                context.read<BrowserProvider>(),
                                                addrState.index,
                                              ),
                                            ),
                                          ],
                                        ],
                                      );
                                    },
                                  ),
                                ),

                                // Refresh button
                                IconButton(
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                      minWidth: 32, minHeight: 32),
                                  icon: const Icon(Icons.refresh,
                                      color: Colors.white, size: 20),
                                  onPressed: () async {
                                    final sp = context.read<ScriptProvider>();
                                    final bp = context.read<BrowserProvider>();
                                    if (sp.isRecording) {
                                      sp.recordAction('刷新网页');
                                    }

                                    // 智能刷新：精准判定是否真正处于欢迎页，杜绝因点击链接后页面过渡期 getUrl() 暂时为 blank 而误重置回初始页
                                    final currentTab = bp.currentTab;
                                    if (currentTab != null) {
                                      final tabUrl = currentTab.url;
                                      final curUrl = (await currentTab
                                                  .controller
                                                  ?.getUrl())
                                              ?.toString() ??
                                          '';
                                      final isReallyWelcome = (curUrl.endsWith(
                                                  'welcome.html') ||
                                              curUrl ==
                                                  'file:///welcome.html') &&
                                          (tabUrl.isEmpty ||
                                              tabUrl == 'about:blank' ||
                                              tabUrl.endsWith('welcome.html'));

                                      if (isReallyWelcome) {
                                        final pageIdx =
                                            await _getCurrentWelcomePageIndex(
                                                currentTab.controller);
                                        WelcomeManager.getWelcomeContent(
                                                forceRefresh: true,
                                                initialPage: pageIdx)
                                            .then((content) {
                                          currentTab.lastWelcomeLoadAt =
                                              DateTime.now();
                                          currentTab.controller?.loadData(
                                            data: content,
                                            mimeType: 'text/html',
                                            encoding: 'utf-8',
                                            baseUrl:
                                                WebUri('file:///welcome.html'),
                                            historyUrl:
                                                WebUri('file:///welcome.html'),
                                          );
                                        });
                                      } else {
                                        try {
                                          await currentTab.controller?.reload();
                                        } catch (_) {
                                          if (tabUrl.isNotEmpty &&
                                              tabUrl != 'about:blank') {
                                            currentTab.controller?.loadUrl(
                                              urlRequest: URLRequest(
                                                  url: WebUri(tabUrl)),
                                            );
                                          }
                                        }
                                      }
                                    }
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                        // 快捷下载管理入口（仅角标数字随 DownloadProvider 局部刷新）
                        Stack(
                          alignment: Alignment.center,
                          children: [
                            IconButton(
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 36, minHeight: 36),
                              icon: const Icon(Icons.download_rounded,
                                  color: Colors.white, size: 21),
                              tooltip: '下载管理',
                              onPressed: () =>
                                  DownloadManagerDialog.show(context),
                            ),
                            Selector<DownloadProvider, int>(
                              selector: (_, dp) => dp.activeCount,
                              builder: (context, activeCount, _) {
                                if (activeCount <= 0) {
                                  return const SizedBox.shrink();
                                }
                                return Positioned(
                                  top: 2,
                                  right: 2,
                                  child: Container(
                                    padding: const EdgeInsets.all(3),
                                    decoration: const BoxDecoration(
                                      color: Colors.redAccent,
                                      shape: BoxShape.circle,
                                    ),
                                    constraints: const BoxConstraints(
                                        minWidth: 15, minHeight: 15),
                                    child: Text(
                                      activeCount > 99 ? '99+' : '$activeCount',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 8.5,
                                        fontWeight: FontWeight.bold,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
                        ),
                        // Menu button area
                        SizedBox(
                          width: 36,
                          child: PopupMenuButton<String>(
                            padding: EdgeInsets.zero,
                            icon: const Icon(Icons.more_vert,
                                color: Colors.white, size: 21),
                            onSelected: (value) {
                              final bp = context.read<BrowserProvider>();
                              if (value == 'downloads') {
                                DownloadManagerDialog.show(context);
                              } else if (value == 'long_screenshot') {
                                final tab = bp.currentTab;
                                final controller = tab?.controller;
                                if (tab == null || controller == null) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                        content: Text('当前页面暂不可截取，请等待加载完成')),
                                  );
                                } else if (tab.isExecutingScript) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                        content: Text('当前标签正在执行脚本，请先停止后再使用长截图')),
                                  );
                                } else {
                                  LongScreenshotDialog.captureAndShow(
                                    this.context,
                                    controller: controller,
                                    pageTitle: tab.title,
                                  );
                                }
                              } else if (value == 'in_page_find') {
                                _openInPageFindBar();
                              } else if (value == 'pick_element') {
                                _startElementPickerMode();
                              } else if (value == 'page_info') {
                                if (bp.currentTab != null) {
                                  Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (context) => PageInfoDialog(
                                        title: bp.currentTab!.title,
                                        url: bp.currentTab!.url,
                                        controller: bp.currentTab!.controller,
                                        tab: bp.currentTab,
                                      ),
                                    ),
                                  );
                                }
                              } else if (value == 'night_mode') {
                                bp.toggleDarkMode(!bp.isDarkMode);
                              } else if (value == 'about') {
                                // 获取应用版本信息（带异常兜底与暗色模式适配）
                                final hostContext = this.context;
                                PackageInfo.fromPlatform().then((packageInfo) {
                                  return '${packageInfo.version}.${packageInfo.buildNumber}';
                                }).catchError((_) => '').then((versionText) {
                                  if (!hostContext.mounted) return;
                                  final isDark = bp.isDarkMode;
                                  final cardBg = isDark
                                      ? const Color(0xFF262626)
                                      : Colors.white;
                                  final titleColor = isDark
                                      ? Colors.white
                                      : Colors.black87;
                                  showDialog(
                                    context: hostContext,
                                    barrierDismissible: true,
                                    builder: (dialogCtx) => GestureDetector(
                                      onTap: () => Navigator.pop(dialogCtx),
                                      child: Dialog(
                                        backgroundColor: Colors.transparent,
                                        insetPadding: const EdgeInsets.all(24),
                                        child: GestureDetector(
                                          onTap: () => Navigator.pop(dialogCtx),
                                          child: Container(
                                            padding: const EdgeInsets.all(24),
                                            decoration: BoxDecoration(
                                              color: cardBg,
                                              borderRadius:
                                                  BorderRadius.circular(16),
                                            ),
                                            child: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                ClipRRect(
                                                  borderRadius:
                                                      BorderRadius.circular(12),
                                                  child: Image.asset(
                                                    'assets/app_icon.png',
                                                    width: 72,
                                                    height: 72,
                                                  ),
                                                ),
                                                const SizedBox(height: 16),
                                                Text(
                                                  'Auok浏览器',
                                                  style: TextStyle(
                                                    fontSize: 20,
                                                    fontWeight: FontWeight.bold,
                                                    color: titleColor,
                                                  ),
                                                ),
                                                if (versionText.isNotEmpty) ...[
                                                  const SizedBox(height: 8),
                                                  Text(
                                                    '版本 $versionText',
                                                    style: const TextStyle(
                                                      color: Colors.grey,
                                                      fontSize: 14,
                                                    ),
                                                  ),
                                                ],
                                                const SizedBox(height: 24),
                                                Text(
                                                  '支持自动化的跨平台浏览器\nBy Lin.',
                                                  textAlign: TextAlign.center,
                                                  style: TextStyle(
                                                    color: titleColor,
                                                    fontSize: 16,
                                                    height: 1.5,
                                                  ),
                                                ),
                                                const SizedBox(height: 18),
                                                OutlinedButton.icon(
                                                  onPressed: () {
                                                    Navigator.pop(dialogCtx);
                                                    _checkAppUpdateOnStartup(
                                                        manual: true);
                                                  },
                                                  icon: const Icon(
                                                    Icons.system_update_alt_rounded,
                                                    size: 16,
                                                  ),
                                                  label: const Text('检查更新'),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                });
                              }
                            },
                            itemBuilder: (context) {
                              final isDark =
                                  context.read<BrowserProvider>().isDarkMode;
                              final menuIconColor = Theme.of(context)
                                      .iconTheme
                                      .color ??
                                  (isDark ? Colors.white70 : Colors.black87);
                              return [
                                PopupMenuItem(
                                  value: 'downloads',
                                  child: Row(
                                    children: [
                                      Icon(Icons.download_rounded,
                                          color: menuIconColor, size: 20),
                                      const SizedBox(width: 12),
                                      const Text('下载管理'),
                                    ],
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'long_screenshot',
                                  child: Row(
                                    children: [
                                      Icon(Icons.screenshot_outlined,
                                          color: menuIconColor, size: 20),
                                      const SizedBox(width: 12),
                                      const Text('网页长截图'),
                                    ],
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'in_page_find',
                                  child: Row(
                                    children: [
                                      Icon(Icons.find_in_page_outlined,
                                          color: menuIconColor, size: 20),
                                      const SizedBox(width: 12),
                                      const Text('页内查找'),
                                    ],
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'pick_element',
                                  child: Row(
                                    children: [
                                      Icon(Icons.my_location_rounded,
                                          color: menuIconColor, size: 20),
                                      const SizedBox(width: 12),
                                      const Text('网页元素拾取'),
                                    ],
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'page_info',
                                  child: Row(
                                    children: [
                                      Icon(Icons.info_outline,
                                          color: menuIconColor, size: 20),
                                      const SizedBox(width: 12),
                                      const Text('页面属性'),
                                    ],
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'night_mode',
                                  child: Row(
                                    children: [
                                      Icon(
                                          isDark
                                              ? Icons.light_mode
                                              : Icons.dark_mode,
                                          color: menuIconColor,
                                          size: 20),
                                      const SizedBox(width: 12),
                                      Text(isDark ? '日间模式' : '夜间模式'),
                                    ],
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'about',
                                  child: Row(
                                    children: [
                                      Icon(Icons.help_outline,
                                          color: menuIconColor, size: 20),
                                      const SizedBox(width: 12),
                                      const Text('关于'),
                                    ],
                                  ),
                                ),
                              ];
                            },
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                    ),
                    bottom: PreferredSize(
                      preferredSize: const Size.fromHeight(3.0),
                      child: ValueListenableBuilder<double>(
                        valueListenable: context
                            .read<BrowserProvider>()
                            .currentProgressNotifier,
                        builder: (context, progress, _) {
                          if (context.read<BrowserProvider>().currentTab !=
                                  null &&
                              progress < 1.0) {
                            return LinearProgressIndicator(
                              value: progress,
                              backgroundColor: Colors.grey[800],
                              valueColor: const AlwaysStoppedAnimation<Color>(
                                  Colors.blue),
                              minHeight: 3.0,
                            );
                          }
                          return const SizedBox(height: 3.0);
                        },
                      ),
                    ),
                    actions: [],
                  ),
                  body: Stack(
                    children: [
                      // WebView 区域：仅在标签列表、当前激活索引、代理配置或 Windows 首屏延后状态变更时重建
                      Selector<
                          BrowserProvider,
                          ({
                            List<String> tabIds,
                            List<String> proxySignatures,
                            int currentIndex,
                            bool deferWindowsInit,
                          })>(
                        selector: (_, bp) => (
                          tabIds: bp.tabs.map((t) => t.id).toList(),
                          proxySignatures:
                              bp.tabs.map((t) => t.proxySignature).toList(),
                          currentIndex: bp.currentIndex,
                          deferWindowsInit:
                              Platform.isWindows && _isAppStarting,
                        ),
                        shouldRebuild: (prev, next) =>
                            prev.currentIndex != next.currentIndex ||
                            prev.deferWindowsInit != next.deferWindowsInit ||
                            !listEquals(prev.tabIds, next.tabIds) ||
                            !listEquals(
                                prev.proxySignatures, next.proxySignatures),
                        builder: (context, tabState, _) {
                          final bp = context.read<BrowserProvider>();
                          if (bp.tabs.isEmpty) {
                            return const Center(
                                child: CircularProgressIndicator());
                          }
                          return IndexedStack(
                            index: tabState.currentIndex,
                            children: bp.tabs
                                .asMap()
                                .entries
                                .map((entry) => BrowserView(
                                      key: ValueKey(entry.value.id),
                                      tab: entry.value,
                                      isActive:
                                          entry.key == tabState.currentIndex,
                                      deferWebViewCreation:
                                          tabState.deferWindowsInit,
                                    ))
                                .toList(),
                          );
                        },
                      ),

                      // 右侧脚本面板：仅随展开状态变化调整位移，panelChild 本体保持稳定不重复创建
                      Selector<BrowserProvider, bool>(
                        selector: (_, bp) => bp.isScriptPanelExpanded,
                        child: RightScriptPanel(
                          onAddScript: () async {
                            final sp = context.read<ScriptProvider>();
                            if (sp.isExecuting) return;
                            final result = await showDialog<Script>(
                              context: context,
                              builder: (context) => const AddScriptDialog(),
                            );
                            if (result != null && mounted && !sp.isExecuting) {
                              sp.addScript(result);
                            }
                          },
                          onGlobalSettings: () {
                            final sp = context.read<ScriptProvider>();
                            if (sp.isExecuting) return;
                            showDialog(
                              context: context,
                              builder: (context) =>
                                  const GlobalSettingsDialog(),
                            );
                          },
                          onExecute: () {
                            final sp = context.read<ScriptProvider>();
                            final bp = context.read<BrowserProvider>();
                            if (sp.isExecuting) {
                              sp.stopExecution();
                            } else {
                              if (bp.currentTab != null &&
                                  bp.currentTab!.controller != null) {
                                sp.startExecution(
                                  bp.currentTab!.controller!,
                                  bp.currentIndex,
                                );
                              }
                            }
                          },
                          onLoad: () {
                            _showLoadScriptDialog(
                                context, context.read<ScriptProvider>());
                          },
                          onRecordScript: () {
                            _handleRecordScriptRequest(
                              context.read<BrowserProvider>(),
                              context.read<ScriptProvider>(),
                            );
                          },
                          onPickElement: _startElementPickerMode,
                        ),
                        builder: (context, isExpanded, panelChild) {
                          return AnimatedPositioned(
                            duration: const Duration(milliseconds: 300),
                            curve: Curves.easeInOut,
                            right: isExpanded ? 0 : -panelWidth,
                            top: 0,
                            bottom: 0,
                            child: SizedBox(
                              width: panelWidth + 24,
                              child: LayoutBuilder(
                                builder: (context, constraints) {
                                  final arrowTop =
                                      (constraints.maxHeight - 60) / 2;
                                  return Stack(
                                    clipBehavior: Clip.none,
                                    children: [
                                      // 脚本面板
                                      Positioned(
                                        top: 0,
                                        bottom: 0,
                                        right: 0,
                                        width: panelWidth,
                                        child: Container(
                                          width: panelWidth,
                                          decoration: const BoxDecoration(
                                            color: Colors.transparent,
                                            borderRadius:
                                                BorderRadius.horizontal(
                                                    left: Radius.circular(12)),
                                            boxShadow: [
                                              BoxShadow(
                                                color: Colors.black26,
                                                blurRadius: 10,
                                                offset: Offset(-2, 0),
                                              ),
                                            ],
                                          ),
                                          child: panelChild!,
                                        ),
                                      ),
                                      // 脚本面板切换按钮（紧贴在面板左侧边缘，严格仅在箭头 24x60 物理区域内响应触碰）
                                      Positioned(
                                        left: 0,
                                        top: arrowTop,
                                        width: 24,
                                        height: 60,
                                        child: GestureDetector(
                                          behavior: HitTestBehavior.opaque,
                                          onTap: () {
                                            // 切换侧边栏时暂时屏蔽并撤销可能被穿透捕获的录制动作
                                            context
                                                .read<ScriptProvider>()
                                                .cancelLastRecordingIfRecent();
                                            context
                                                .read<BrowserProvider>()
                                                .toggleScriptPanel();
                                          },
                                          child: Container(
                                            width: 24,
                                            height: 60,
                                            decoration: BoxDecoration(
                                              color: Colors.grey[800],
                                              borderRadius:
                                                  const BorderRadius.only(
                                                topLeft: Radius.circular(12),
                                                bottomLeft: Radius.circular(12),
                                              ),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: Colors.black
                                                      .withValues(alpha: 0.3),
                                                  blurRadius: 4,
                                                  offset: const Offset(-2, 0),
                                                ),
                                              ],
                                            ),
                                            child: Icon(
                                              isExpanded
                                                  ? Icons.chevron_right
                                                  : Icons.chevron_left,
                                              color: Colors.white,
                                              size: 20,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ),
                          );
                        },
                      ),

                      // 脚本录制浮窗
                      const ScriptRecordingOverlay(),

                      // 脚本执行极简悬浮状态胶囊（侧边栏收起时显示）
                      const FloatingCapsule(),

                      // 页内查找悬浮条（Ctrl+F 或菜单触发）
                      if (_isFindBarVisible) _buildInPageFindBar(),

                      // 网页元素拾取状态顶条
                      if (_isPickingElement) _buildElementPickerBanner(),
                    ],
                  ),
                  bottomNavigationBar: _buildBottomBar(context),
                ),
              ),
            ),
          ),

          // 开屏启动 Loading 层（等待网络与初始化就绪并平滑淡出后彻底卸载，避免后台空转动画）
          if (_showSplashOverlay)
            AnimatedOpacity(
              opacity: _isAppStarting ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 450),
              curve: Curves.easeInOutCubic,
              onEnd: () {
                if (!_isAppStarting && _showSplashOverlay && mounted) {
                  setState(() {
                    _showSplashOverlay = false;
                  });
                }
              },
              child: IgnorePointer(
                ignoring: !_isAppStarting,
                child: SplashScreenView(isStarting: _isAppStarting),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBottomBar(BuildContext context) {
    return Selector<
        BrowserProvider,
        ({
          bool canGoBack,
          bool canGoForward,
          int tabCount,
        })>(
      selector: (_, bp) {
        final tab = bp.currentTab;
        return (
          canGoBack: tab?.canGoBack ?? false,
          canGoForward: tab?.canGoForward ?? false,
          tabCount: bp.tabs.length,
        );
      },
      builder: (context, bottomState, _) {
        return Container(
          color: Colors.grey[850],
          child: SafeArea(
            top: false,
            child: SizedBox(
              height: 50,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  GestureDetector(
                    onLongPress: bottomState.canGoBack
                        ? () {
                            final browser = context.read<BrowserProvider>();
                            if (browser.currentTab != null) {
                              _showBackForwardHistoryMenu(
                                  context, browser.currentTab!, true);
                            }
                          }
                        : null,
                    child: IconButton(
                      icon: Icon(
                        Icons.arrow_back,
                        color: bottomState.canGoBack
                            ? Colors.white
                            : Colors.white38,
                      ),
                      tooltip: '后退 (长按查看历史)',
                      onPressed: bottomState.canGoBack
                          ? () => _handleGoBack(
                                context.read<BrowserProvider>(),
                                context.read<ScriptProvider>(),
                              )
                          : null,
                    ),
                  ),
                  GestureDetector(
                    onLongPress: bottomState.canGoForward
                        ? () {
                            final browser = context.read<BrowserProvider>();
                            if (browser.currentTab != null) {
                              _showBackForwardHistoryMenu(
                                  context, browser.currentTab!, false);
                            }
                          }
                        : null,
                    child: IconButton(
                      icon: Icon(
                        Icons.arrow_forward,
                        color: bottomState.canGoForward
                            ? Colors.white
                            : Colors.white38,
                      ),
                      tooltip: '前进 (长按查看历史)',
                      onPressed: bottomState.canGoForward
                          ? () => _handleGoForward(
                                context.read<BrowserProvider>(),
                                context.read<ScriptProvider>(),
                              )
                          : null,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.menu, color: Colors.white),
                    onPressed: () {
                      final parentContext = this.context;
                      final browser = parentContext.read<BrowserProvider>();
                      final scriptProvider =
                          parentContext.read<ScriptProvider>();
                      final downloadProvider =
                          parentContext.read<DownloadProvider>();
                      showModalBottomSheet(
                        context: parentContext,
                        backgroundColor: Colors.transparent,
                        builder: (sheetContext) => BottomGridMenu(
                          isAutoRefreshActive:
                              browser.currentTab?.isAutoRefreshActive ?? false,
                          isExecuting: scriptProvider.isExecuting,
                          isRecording: scriptProvider.isRecording,
                          onBookmarksHistory: () {
                            Navigator.pop(sheetContext);
                            if (!parentContext.mounted) return;
                            Navigator.push(
                              parentContext,
                              MaterialPageRoute(
                                builder: (_) => const BookmarksHistoryDialog(),
                              ),
                            );
                          },
                          onAutoRefresh: () {
                            Navigator.pop(sheetContext);
                            if (!parentContext.mounted) return;
                            if (browser.currentTab != null) {
                              if (browser.currentTab!.isAutoRefreshActive) {
                                browser.currentTab!.stopAutoRefresh();
                                ScaffoldMessenger.of(parentContext)
                                    .showSnackBar(
                                  const SnackBar(content: Text('已取消自动刷新')),
                                );
                              } else {
                                final messenger =
                                    ScaffoldMessenger.of(parentContext);
                                showDialog(
                                  context: parentContext,
                                  builder: (_) => AutoRefreshDialog(
                                    onConfirm: (interval, count) {
                                      browser.currentTab!
                                          .startAutoRefresh(interval, count);
                                      messenger.showSnackBar(
                                        SnackBar(
                                          content: Text(
                                              '已开启自动刷新: $interval秒, ${count == 0 ? "无限" : count}次'),
                                        ),
                                      );
                                    },
                                  ),
                                );
                              }
                            }
                          },
                          onRecordScript: () {
                            Navigator.pop(sheetContext);
                            _handleRecordScriptRequest(
                                browser, scriptProvider);
                          },
                          onCookieManager: () {
                            Navigator.pop(sheetContext);
                            if (!parentContext.mounted) return;
                            if (browser.currentTab != null &&
                                browser.currentTab!.url.isNotEmpty &&
                                !browser.currentTab!.url
                                    .startsWith('file://')) {
                              showDialog(
                                context: parentContext,
                                builder: (_) => CookieManagerDialog(
                                  currentUrl: browser.currentTab!.url,
                                  onReloadRequired: () {
                                    browser.currentTab!.controller?.reload();
                                  },
                                ),
                              );
                            } else {
                              ScaffoldMessenger.of(parentContext).showSnackBar(
                                const SnackBar(
                                    content: Text('请先打开目标网页后再管理 Cookie/账号')),
                              );
                            }
                          },
                          activeDownloadCount: downloadProvider.activeCount,
                          onDownloads: () {
                            Navigator.pop(sheetContext);
                            if (parentContext.mounted) {
                              DownloadManagerDialog.show(parentContext);
                            }
                          },
                          onSettings: () {
                            Navigator.pop(sheetContext);
                            if (!parentContext.mounted) return;
                            showDialog(
                              context: parentContext,
                              builder: (_) => const BrowserSettingsDialog(),
                            );
                          },
                        ),
                      );
                    },
                  ),
                  IconButton(
                    icon: _buildTabCountIcon(
                      count: bottomState.tabCount,
                      bgColor: Colors.grey[850] ?? const Color(0xFF303030),
                    ),
                    tooltip: '标签页 (${bottomState.tabCount})',
                    onPressed: () {
                      _showTabsList(context, context.read<BrowserProvider>());
                    },
                  ),
                  TextButton(
                    onPressed: () => _handleAuButtonPressed(context),
                    child: const Text(
                      'AU',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// 绘制带有当前标签数量的双层叠放标签图标（参考移动端多标签按钮设计）
  Widget _buildTabCountIcon({required int count, required Color bgColor}) {
    final displayText = count > 99 ? '99+' : '$count';
    final fontSize = count > 99
        ? 7.5
        : (count >= 10 ? 9.0 : 10.5);

    return SizedBox(
      width: 22,
      height: 22,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 后层标签框（偏左上）
          Positioned(
            left: 1,
            top: 1,
            child: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white, width: 1.6),
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          ),
          // 前层标签框（偏右下，带底栏背景色遮盖重叠边缘）
          Positioned(
            left: 4.5,
            top: 4.5,
            child: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                color: bgColor,
                border: Border.all(color: Colors.white, width: 1.6),
                borderRadius: BorderRadius.circular(3),
              ),
              alignment: Alignment.center,
              child: Text(
                displayText,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: fontSize,
                  fontWeight: FontWeight.bold,
                  height: 1.0,
                ),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 统一处理点击「录制脚本 / 停止录制」的逻辑（含录制中切换停止、已有脚本提醒选择追加或清空重录）
  Future<void> _handleRecordScriptRequest(
    BrowserProvider browser,
    ScriptProvider scriptProvider,
  ) async {
    if (scriptProvider.isRecording) {
      scriptProvider.stopRecording();
      browser.openScriptPanel();
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(
            const SnackBar(
              content: Text('录制已结束'),
              duration: Duration(milliseconds: 900),
            ),
          );
      }
      return;
    }

    final currentTab = browser.currentTab;
    if (currentTab == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请先打开一个网页')),
        );
      }
      return;
    }

    if (scriptProvider.isExecuting) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('脚本正在执行中，请先停止后再录制')),
        );
      }
      return;
    }

    if (currentTab.scripts.isNotEmpty) {
      if (!mounted) return;
      final choice = await showDialog<String>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          backgroundColor: const Color(0xFF2B2B2B),
          title: Text(
            '已有脚本 (${currentTab.scripts.length} 条)',
            style: const TextStyle(color: Colors.white, fontSize: 16),
          ),
          content: const Text(
            '当前标签页已存在脚本，请选择继续录制的方式：',
            style: TextStyle(color: Colors.white70, fontSize: 13.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, 'cancel'),
              child: const Text('取消', style: TextStyle(color: Colors.white60)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, 'clear'),
              child:
                  const Text('清空并重录', style: TextStyle(color: Colors.redAccent)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, 'append'),
              child: const Text('追加录制',
                  style: TextStyle(color: Colors.lightBlueAccent)),
            ),
          ],
        ),
      );

      if (choice == null || choice == 'cancel' || !mounted) return;
      if (choice == 'clear') {
        scriptProvider.clearScripts();
      }
      browser.closeScriptPanel();
      await scriptProvider.startRecording();
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(
            SnackBar(
              content: Text(
                  choice == 'clear' ? '已清空原脚本，开始录制...' : '开始追加录制脚本...'),
              duration: const Duration(milliseconds: 1100),
            ),
          );
      }
      return;
    }

    browser.closeScriptPanel();
    await scriptProvider.startRecording();
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          const SnackBar(
            content: Text('开始录制脚本...'),
            duration: Duration(milliseconds: 1000),
          ),
        );
    }
  }

  void _showTabsList(BuildContext context, BrowserProvider browser) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (bottomSheetContext) =>
          Consumer2<BrowserProvider, ScriptProvider>(
        builder: (context, currentBrowser, scriptProvider, child) => Container(
          height: 500,
          decoration: const BoxDecoration(
            color: Color(0xFF222222),
            borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
          ),
          child: SafeArea(
            child: Column(
              children: [
                // 顶部标题与群控快捷操作条（单排均分，清晰不挤占、不重复）
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            '标签页管理 (${currentBrowser.tabs.length})',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const Spacer(),
                          const Text(
                            '长按卡片可配置窗口/定时',
                            style: TextStyle(
                              color: Colors.white38,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          _buildGroupActionChip(
                            icon: Icons.play_arrow_rounded,
                            label: '全部开始',
                            color: Colors.greenAccent,
                            onTap: () {
                              final idleRunnable = currentBrowser.tabs
                                  .where((t) =>
                                      !t.isExecutingScript &&
                                      t.scripts.isNotEmpty)
                                  .toList();
                              final started = scriptProvider.startBatchExecution(
                                idleRunnable,
                                currentBrowser.tabs,
                              );
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    started > 0
                                        ? '已群控启动 $started 个标签页脚本'
                                        : '没有可启动的脚本窗口',
                                  ),
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 6),
                          _buildGroupActionChip(
                            icon: Icons.pause_rounded,
                            label: '全部暂停',
                            color: Colors.amberAccent,
                            onTap: () {
                              final running = currentBrowser.tabs
                                  .where((t) => t.isExecutingScript)
                                  .toList();
                              final count = scriptProvider.pauseOrResumeBatch(
                                running,
                                pause: true,
                              );
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    count > 0
                                        ? '已暂停 $count 个运行中的窗口'
                                        : '没有可暂停的运行窗口',
                                  ),
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 6),
                          _buildGroupActionChip(
                            icon: Icons.stop_rounded,
                            label: '全部停止',
                            color: Colors.redAccent,
                            onTap: () {
                              final running = currentBrowser.tabs
                                  .where((t) => t.isExecutingScript)
                                  .toList();
                              final count =
                                  scriptProvider.stopBatchExecution(running);
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    count > 0
                                        ? '已停止 $count 个运行中的窗口'
                                        : '当前无运行中窗口',
                                  ),
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 6),
                          _buildGroupActionChip(
                            icon: Icons.sync_alt_rounded,
                            label: '同步配置',
                            color: Colors.lightBlueAccent,
                            onTap: () => _handleTabsMenuAction(
                              this.context,
                              bottomSheetContext,
                              currentBrowser,
                              scriptProvider,
                              'sync_scripts_multi',
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: currentBrowser.tabs.length,
                    itemBuilder: (context, index) {
                      final tab = currentBrowser.tabs[index];
                      final isSelected = index == currentBrowser.currentIndex;
                      final canClose = currentBrowser.canCloseTab(index);
                      final displayTitle =
                          tab.customName != null && tab.customName!.isNotEmpty
                              ? tab.customName!
                              : (tab.title.isEmpty ? '无标题' : tab.title);

                      final isExecuting = tab.isExecutingScript;
                      final statusSummary = tab.executionStatusSummary;

                      // 脚本文件名（如 【书怪】.zds）
                      final scriptFileName = tab.scriptFilePath != null
                          ? path.basename(tab.scriptFilePath!)
                          : '';

                      return Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFF333333),
                          borderRadius: BorderRadius.circular(8),
                          border: isSelected
                              ? Border.all(color: Colors.white, width: 1.5)
                              : null,
                        ),
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () {
                              currentBrowser.setCurrentIndex(index);
                              Navigator.pop(context);
                            },
                            onLongPress: () {
                              _showEditTabDialog(context, currentBrowser, index);
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 10,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  // 左侧信息展示区
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        // 正在执行脚本的标签右上角显示：【脚本名】.zds 全局:1/1,列表:241/302
                                        if (isExecuting &&
                                            statusSummary.isNotEmpty) ...[
                                          Align(
                                            alignment: Alignment.centerRight,
                                            child: Padding(
                                              padding: const EdgeInsets.only(
                                                  bottom: 2),
                                              child: Text(
                                                scriptFileName.isNotEmpty
                                                    ? '$scriptFileName $statusSummary'
                                                    : statusSummary,
                                                style: TextStyle(
                                                  color: tab.isPaused
                                                      ? Colors.amberAccent
                                                      : Colors.white,
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.normal,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                          ),
                                        ],
                                        // 序号与标题
                                        Text(
                                          '${index + 1}. $displayTitle',
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 16,
                                            fontWeight: FontWeight.normal,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        // 无论是否执行脚本，均展示该标签页的当前网址
                                        const SizedBox(height: 3),
                                        Text(
                                          tab.url.isEmpty
                                              ? 'about:blank'
                                              : tab.url,
                                          style: const TextStyle(
                                            color: Colors.white54,
                                            fontSize: 12,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        if (currentBrowser.isNoImageForTab(tab) ||
                                            tab.hasProxy ||
                                            currentBrowser.isMutedForTab(tab) ||
                                            tab.hasActiveSchedule) ...[
                                          const SizedBox(height: 5),
                                          Wrap(
                                            spacing: 5,
                                            runSpacing: 4,
                                            children: [
                                              if (currentBrowser
                                                  .isNoImageForTab(tab))
                                                AppDialogTheme.buildMiniCapsule(
                                                  label: '无图',
                                                  color: Colors.orangeAccent,
                                                ),
                                              if (tab.hasProxy)
                                                AppDialogTheme.buildMiniCapsule(
                                                  label: '代理',
                                                  color: Colors.cyanAccent,
                                                ),
                                              if (currentBrowser
                                                  .isMutedForTab(tab))
                                                AppDialogTheme.buildMiniCapsule(
                                                  label: '静音',
                                                  color: Colors.purpleAccent,
                                                ),
                                              if (tab.hasActiveSchedule &&
                                                  tab.scheduleNextTriggerAt !=
                                                      null)
                                                AppDialogTheme.buildMiniCapsule(
                                                  label:
                                                      '定时 ${tab.scheduleNextTriggerAt!.hour.toString().padLeft(2, '0')}:${tab.scheduleNextTriggerAt!.minute.toString().padLeft(2, '0')}',
                                                  color:
                                                      Colors.lightGreenAccent,
                                                ),
                                            ],
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  // 右侧关闭按钮（与截图完全一致的圆圈叉号）
                                  GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      if (!canClose) {
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          const SnackBar(
                                            content:
                                                Text('该标签页正在执行脚本，无法关闭'),
                                            duration: Duration(seconds: 2),
                                          ),
                                        );
                                        return;
                                      }

                                      if (currentBrowser.tabs.length <= 1) {
                                        currentBrowser.removeTab(index);
                                        Navigator.pop(context);
                                        _addNewTab();
                                      } else {
                                        currentBrowser.removeTab(index);
                                      }
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.all(4.0),
                                      child: Icon(
                                        Icons.cancel,
                                        color: canClose
                                            ? Colors.white
                                            : Colors.white60,
                                        size: 22,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                Container(
                  height: 1,
                  color: Colors.white10,
                ),
                // 底部操作栏：取消 | 新建窗口 | 三点更多菜单
                Container(
                  height: 56,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text(
                            '取消',
                            style: TextStyle(color: Colors.white, fontSize: 16),
                          ),
                        ),
                      ),
                      Container(
                        width: 1,
                        height: 24,
                        color: Colors.white24,
                      ),
                      Expanded(
                        child: TextButton(
                          onPressed: () async {
                            Navigator.pop(context);
                            await _addNewTab();
                          },
                          child: const Text(
                            '新建窗口',
                            style: TextStyle(color: Colors.white, fontSize: 16),
                          ),
                        ),
                      ),
                      Container(
                        width: 1,
                        height: 24,
                        color: Colors.white24,
                      ),
                      // 精简多选批量操作菜单（不重复顶部一键按钮，紧凑图标对齐）
                      Theme(
                        data: Theme.of(context).copyWith(
                          cardColor: const Color(0xFF282D37),
                        ),
                        child: PopupMenuButton<String>(
                          icon: const Icon(Icons.more_vert, color: Colors.white),
                          color: const Color(0xFF282D37),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                            side: const BorderSide(color: Colors.white12),
                          ),
                          offset: const Offset(0, -245),
                          onSelected: (action) {
                            _handleTabsMenuAction(
                              this.context,
                              bottomSheetContext,
                              currentBrowser,
                              scriptProvider,
                              action,
                            );
                          },
                          itemBuilder: (context) => [
                            _buildTabsMenuItem(
                              'start_multi',
                              '选窗启动脚本',
                              Icons.playlist_play_rounded,
                            ),
                            _buildTabsMenuItem(
                              'stop_multi',
                              '选窗停止脚本',
                              Icons.stop_circle_outlined,
                            ),
                            _buildTabsMenuItem(
                              'refresh_multi',
                              '刷新多个窗口',
                              Icons.refresh_rounded,
                            ),
                            _buildTabsMenuItem(
                              'close_multi',
                              '关闭多个窗口',
                              Icons.close_fullscreen_rounded,
                            ),
                            _buildTabsMenuItem(
                              'load_script_multi',
                              '读取脚本到多窗',
                              Icons.folder_open_rounded,
                            ),
                            _buildTabsMenuItem(
                              'open_bookmarks_multi',
                              '从书签打开多窗',
                              Icons.bookmarks_outlined,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  PopupMenuItem<String> _buildTabsMenuItem(
      String value, String text, IconData icon) {
    return PopupMenuItem<String>(
      value: value,
      height: 38,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 17, color: Colors.white70),
          const SizedBox(width: 10),
          Text(
            text,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  /// 处理标签页底栏三点菜单中的 7 个多窗口功能
  Future<void> _handleTabsMenuAction(
    BuildContext rootContext,
    BuildContext bottomSheetContext,
    BrowserProvider currentBrowser,
    ScriptProvider scriptProvider,
    String action,
  ) async {
    switch (action) {
      case 'stop_multi':
        final executingTabs =
            currentBrowser.tabs.where((t) => t.isExecutingScript).toList();
        if (executingTabs.isEmpty) {
          ScaffoldMessenger.of(rootContext).showSnackBar(
            const SnackBar(content: Text('当前没有正在执行脚本的窗口')),
          );
          return;
        }
        final selectedTabs = await _showTabSelectionDialog(
          context: rootContext,
          browser: currentBrowser,
          title: '停止执行多个窗口',
          confirmText: '停止执行',
          confirmColor: Colors.redAccent,
          initialSelectedTabs: executingTabs,
          filterTab: (tab) => tab.isExecutingScript,
        );
        if (selectedTabs != null && selectedTabs.isNotEmpty) {
          for (var tab in selectedTabs) {
            scriptProvider.stopExecution(tab);
          }
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              SnackBar(content: Text('已停止 ${selectedTabs.length} 个窗口的脚本执行')),
            );
          }
        }
        break;

      case 'pause_multi':
        final executingTabs =
            currentBrowser.tabs.where((t) => t.isExecutingScript).toList();
        if (executingTabs.isEmpty) {
          ScaffoldMessenger.of(rootContext).showSnackBar(
            const SnackBar(content: Text('当前没有正在执行脚本的窗口')),
          );
          return;
        }
        final selectedTabs = await _showTabSelectionDialog(
          context: rootContext,
          browser: currentBrowser,
          title: '暂停执行多个窗口',
          confirmText: '暂停执行',
          confirmColor: Colors.amberAccent,
          initialSelectedTabs:
              executingTabs.where((t) => !t.isPaused).toList(),
          filterTab: (tab) => tab.isExecutingScript,
        );
        if (selectedTabs != null && selectedTabs.isNotEmpty) {
          for (var tab in selectedTabs) {
            scriptProvider.pauseExecution(tab);
          }
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              SnackBar(content: Text('已暂停 ${selectedTabs.length} 个窗口的脚本执行')),
            );
          }
        }
        break;

      case 'start_multi':
        final readyTabs = currentBrowser.tabs
            .where((t) => t.scripts.isNotEmpty && !t.isExecutingScript)
            .toList();
        if (readyTabs.isEmpty) {
          ScaffoldMessenger.of(rootContext).showSnackBar(
            const SnackBar(content: Text('暂无可开始执行脚本的窗口（需先添加或读取脚本）')),
          );
          return;
        }
        final selectedTabs = await _showTabSelectionDialog(
          context: rootContext,
          browser: currentBrowser,
          title: '开始执行多个窗口',
          confirmText: '开始执行',
          confirmColor: Colors.greenAccent,
          initialSelectedTabs: readyTabs,
          filterTab: (tab) =>
              tab.scripts.isNotEmpty && !tab.isExecutingScript,
        );
        if (selectedTabs != null && selectedTabs.isNotEmpty) {
          for (var tab in selectedTabs) {
            if (tab.controller != null) {
              final tabIndex = currentBrowser.tabs.indexOf(tab);
              scriptProvider.startExecution(tab.controller!, tabIndex, tab);
            }
          }
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              SnackBar(content: Text('已开始执行 ${selectedTabs.length} 个窗口的脚本')),
            );
          }
        }
        break;

      case 'refresh_multi':
        final selectedTabs = await _showTabSelectionDialog(
          context: rootContext,
          browser: currentBrowser,
          title: '刷新多个窗口',
          confirmText: '确认刷新',
          confirmColor: Colors.blueAccent,
          initialSelectedTabs: currentBrowser.tabs,
        );
        if (selectedTabs != null && selectedTabs.isNotEmpty) {
          for (var tab in selectedTabs) {
            tab.controller?.reload();
          }
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              SnackBar(content: Text('已刷新 ${selectedTabs.length} 个窗口')),
            );
          }
        }
        break;

      case 'close_multi':
        final nonCurrentTabs = currentBrowser.tabs
            .where((t) => t != currentBrowser.currentTab && !t.isExecutingScript)
            .toList();
        final selectedTabs = await _showTabSelectionDialog(
          context: rootContext,
          browser: currentBrowser,
          title: '关闭多个窗口',
          confirmText: '关闭窗口',
          confirmColor: Colors.redAccent,
          initialSelectedTabs: nonCurrentTabs.isNotEmpty
              ? nonCurrentTabs
              : currentBrowser.tabs.where((t) => !t.isExecutingScript).toList(),
          filterTab: (tab) => !tab.isExecutingScript,
        );
        if (selectedTabs != null && selectedTabs.isNotEmpty) {
          final toClose = List<BrowserTab>.from(selectedTabs);
          for (var tab in toClose) {
            final idx = currentBrowser.tabs.indexOf(tab);
            if (idx != -1) {
              currentBrowser.removeTab(idx);
            }
          }
          if (currentBrowser.tabs.isEmpty) {
            await _addNewTab();
          }
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              SnackBar(content: Text('已关闭 ${toClose.length} 个窗口')),
            );
          }
        }
        break;

      case 'load_script_multi':
        // 1. 先选择脚本文件
        final filePath = await _showPickScriptDialog(rootContext);
        if (filePath == null) return;
        final file = File(filePath);
        if (!await file.exists()) {
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              const SnackBar(content: Text('脚本文件不存在')),
            );
          }
          return;
        }
        final scriptContent = await file.readAsString();
        if (!rootContext.mounted) return;

        // 2. 选择要批量应用的窗口
        final selectedTabs = await _showTabSelectionDialog(
          context: rootContext,
          browser: currentBrowser,
          title: '读取脚本到多个窗口',
          subtitle: '脚本: ${path.basename(filePath)}',
          confirmText: '批量应用',
          confirmColor: Colors.blueAccent,
          initialSelectedTabs: currentBrowser.tabs,
        );
        if (selectedTabs != null && selectedTabs.isNotEmpty) {
          for (var tab in selectedTabs) {
            scriptProvider.importScriptToTab(scriptContent, tab, filePath);
          }
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              SnackBar(
                content: Text(
                    '已将 ${path.basename(filePath)} 读取到 ${selectedTabs.length} 个窗口'),
              ),
            );
          }
        }
        break;

      case 'sync_scripts_multi':
        final sourceTab = currentBrowser.currentTab;
        if (sourceTab == null) return;
        final otherTabs =
            currentBrowser.tabs.where((t) => t != sourceTab).toList();
        if (otherTabs.isEmpty) {
          ScaffoldMessenger.of(rootContext).showSnackBar(
            const SnackBar(content: Text('请先新建其他窗口后再同步配置')),
          );
          return;
        }
        final targets = await _showTabSelectionDialog(
          context: rootContext,
          browser: currentBrowser,
          title: '同步当前脚本与配置到选中窗口',
          subtitle: '将当前窗口的脚本队列、延迟、循环与模式复制到目标窗口',
          confirmText: '一键同步',
          confirmColor: Colors.blueAccent,
          initialSelectedTabs: otherTabs
              .where((t) => !t.isExecutingScript)
              .toList(),
          filterTab: (t) => t != sourceTab,
        );
        if (targets != null && targets.isNotEmpty) {
          final count = scriptProvider.cloneScriptsAndConfigToTabs(
            sourceTab: sourceTab,
            targetTabs: targets,
            copyExecutionConfig: true,
          );
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              SnackBar(content: Text('已将脚本与配置同步到 $count 个窗口')),
            );
          }
        }
        break;

      case 'open_bookmarks_multi':
        if (currentBrowser.bookmarks.isEmpty) {
          ScaffoldMessenger.of(rootContext).showSnackBar(
            const SnackBar(content: Text('暂无书签，请先收藏网址')),
          );
          return;
        }
        final selectedBookmarks = await _showBookmarksMultiSelectDialog(
          context: rootContext,
          bookmarks: currentBrowser.bookmarks,
        );
        if (selectedBookmarks != null && selectedBookmarks.isNotEmpty) {
          if (bottomSheetContext.mounted) {
            Navigator.pop(bottomSheetContext);
          }

          final canReuseBlankTab = currentBrowser.tabs.length == 1 &&
              (currentBrowser.tabs.first.url == 'about:blank' ||
                  currentBrowser.tabs.first.url.endsWith('welcome.html')) &&
              !currentBrowser.tabs.first.isExecutingScript &&
              currentBrowser.tabs.first.controller != null;

          for (int i = 0; i < selectedBookmarks.length; i++) {
            final b = selectedBookmarks[i];
            if (i == 0 && canReuseBlankTab) {
              final targetUrl = BrowserProvider.normalizeUrl(b.url);
              final firstTab = currentBrowser.tabs.first;
              firstTab.url = targetUrl;
              firstTab.title = b.title;
              currentBrowser.updateTabInfo(0, targetUrl, b.title);
              firstTab.controller?.loadUrl(
                  urlRequest: URLRequest(url: WebUri(targetUrl)));
            } else {
              await currentBrowser.addTab(
                initialUrl: b.url,
                initialTitle: b.title,
                switchToNewTab: i == selectedBookmarks.length - 1,
              );
            }
          }
          if (rootContext.mounted) {
            ScaffoldMessenger.of(rootContext).showSnackBar(
              SnackBar(content: Text('已从书签打开 ${selectedBookmarks.length} 个新窗口')),
            );
          }
        }
        break;
    }
  }

  /// 通用多窗口选择弹窗（支持全选/全不选、状态展示与批量操作）
  Future<List<BrowserTab>?> _showTabSelectionDialog({
    required BuildContext context,
    required BrowserProvider browser,
    required String title,
    String? subtitle,
    required String confirmText,
    required Color confirmColor,
    required List<BrowserTab> initialSelectedTabs,
    bool Function(BrowserTab)? filterTab,
  }) {
    final candidateTabs = filterTab != null
        ? browser.tabs.where(filterTab).toList()
        : browser.tabs;

    if (candidateTabs.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有符合操作条件的窗口')),
      );
      return Future.value(null);
    }

    final selected = Set<BrowserTab>.from(initialSelectedTabs);

    return showDialog<List<BrowserTab>>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setState) {
          final isAllSelected = selected.length == candidateTabs.length;

          return AlertDialog(
            backgroundColor: const Color(0xFF2B2B2B),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: Colors.white12),
            ),
            titlePadding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            contentPadding: const EdgeInsets.symmetric(horizontal: 12),
            actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            title: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),
                TextButton(
                  onPressed: () {
                    setState(() {
                      if (isAllSelected) {
                        selected.clear();
                      } else {
                        selected.addAll(candidateTabs);
                      }
                    });
                  },
                  child: Text(
                    isAllSelected ? '全不选' : '全选',
                    style: const TextStyle(color: Colors.blueAccent),
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              height: 320,
              child: ListView.builder(
                itemCount: candidateTabs.length,
                itemBuilder: (context, idx) {
                  final tab = candidateTabs[idx];
                  final originalIndex = browser.tabs.indexOf(tab);
                  final isChecked = selected.contains(tab);
                  final displayTitle =
                      tab.customName != null && tab.customName!.isNotEmpty
                          ? tab.customName!
                          : (tab.title.isEmpty ? '无标题' : tab.title);

                  return CheckboxListTile(
                    value: isChecked,
                    activeColor: confirmColor,
                    checkColor: Colors.black,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                    title: Text(
                      '${originalIndex + 1}. $displayTitle',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      tab.isExecutingScript
                          ? '正在执行脚本 (${tab.scripts.length}步)'
                          : (tab.url.isEmpty ? 'about:blank' : tab.url),
                      style: TextStyle(
                        color: tab.isExecutingScript
                            ? Colors.amberAccent
                            : Colors.white54,
                        fontSize: 11,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onChanged: (val) {
                      setState(() {
                        if (val == true) {
                          selected.add(tab);
                        } else {
                          selected.remove(tab);
                        }
                      });
                    },
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx, null),
                child: const Text('取消', style: TextStyle(color: Colors.white54)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: confirmColor,
                  foregroundColor: Colors.black,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                onPressed: selected.isEmpty
                    ? null
                    : () => Navigator.pop(dialogCtx, selected.toList()),
                child: Text('$confirmText (${selected.length})'),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 批量从书签选择对话框
  Future<List<dynamic>?> _showBookmarksMultiSelectDialog({
    required BuildContext context,
    required List<dynamic> bookmarks,
  }) {
    final selected = Set<dynamic>.from(bookmarks);

    return showDialog<List<dynamic>>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (context, setState) {
          final isAllSelected = selected.length == bookmarks.length;

          return AlertDialog(
            backgroundColor: const Color(0xFF2B2B2B),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: Colors.white12),
            ),
            title: Row(
              children: [
                const Expanded(
                  child: Text(
                    '从书签打开多个窗口',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    setState(() {
                      if (isAllSelected) {
                        selected.clear();
                      } else {
                        selected.addAll(bookmarks);
                      }
                    });
                  },
                  child: Text(
                    isAllSelected ? '全不选' : '全选',
                    style: const TextStyle(color: Colors.blueAccent),
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              height: 320,
              child: ListView.builder(
                itemCount: bookmarks.length,
                itemBuilder: (context, idx) {
                  final b = bookmarks[idx];
                  final isChecked = selected.contains(b);

                  return CheckboxListTile(
                    value: isChecked,
                    activeColor: Colors.blueAccent,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                    title: Text(
                      b.title ?? '未命名书签',
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      b.url ?? '',
                      style: const TextStyle(color: Colors.white54, fontSize: 11),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onChanged: (val) {
                      setState(() {
                        if (val == true) {
                          selected.add(b);
                        } else {
                          selected.remove(b);
                        }
                      });
                    },
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx, null),
                child: const Text('取消', style: TextStyle(color: Colors.white54)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.blueAccent,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                onPressed: selected.isEmpty
                    ? null
                    : () => Navigator.pop(dialogCtx, selected.toList()),
                child: Text('打开所选 (${selected.length})'),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 选择脚本文件对话框（供批量读取到多个窗口使用）
  Future<String?> _showPickScriptDialog(BuildContext context) async {
    final savedScripts = await FileManager.getSavedScripts();

    if (!context.mounted) return null;

    return showDialog<String>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: const Color(0xFF2C2C2C),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: Colors.white12),
        ),
        title: const Text(
          '选择要读取的脚本',
          style: TextStyle(color: Colors.white, fontSize: 18),
        ),
        content: SizedBox(
          width: double.maxFinite,
          height: 300,
          child: savedScripts.isEmpty
              ? const Center(
                  child: Text(
                    '暂无本地保存的脚本\n可点击下方从外部文件选择',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54),
                  ),
                )
              : ListView.builder(
                  itemCount: savedScripts.length,
                  itemBuilder: (context, index) {
                    final file = savedScripts[index];
                    final fileName = path.basename(file.path);
                    return ListTile(
                      contentPadding:
                          const EdgeInsets.symmetric(horizontal: 8),
                      leading: const Icon(Icons.description,
                          color: Colors.blueAccent),
                      title: Text(
                        fileName,
                        style: const TextStyle(color: Colors.white),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => Navigator.pop(dialogCtx, file.path),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, null),
            child: const Text('取消', style: TextStyle(color: Colors.white54)),
          ),
          TextButton(
            onPressed: () async {
              FilePickerResult? pickResult = await FilePicker.platform.pickFiles(
                dialogTitle: '选择脚本文件',
                type: FileType.any,
              );
              if (pickResult != null && pickResult.files.single.path != null) {
                final p = pickResult.files.single.path!;
                if (p.toLowerCase().endsWith('.json') ||
                    p.toLowerCase().endsWith('.zds')) {
                  if (dialogCtx.mounted) {
                    Navigator.pop(dialogCtx, p);
                  }
                  return;
                }
              }
              if (dialogCtx.mounted) {
                Navigator.pop(dialogCtx, null);
              }
            },
            child: const Text('从外部文件选择...',
                style: TextStyle(color: Colors.blueAccent)),
          ),
        ],
      ),
    );
  }

  void _showEditTabDialog(
      BuildContext context, BrowserProvider browser, int index) {
    showDialog(
      context: context,
      builder: (_) => WindowSettingsDialog(tabIndex: index),
    );
  }

  void _showLoadScriptDialog(
      BuildContext context, ScriptProvider scriptProvider) {
    final TextEditingController controller = TextEditingController();

    showDialog(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: Colors.black87,
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '读取脚本',
                style: TextStyle(color: Colors.white, fontSize: 18),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: controller,
                style: const TextStyle(color: Colors.white),
                maxLines: 10,
                decoration: const InputDecoration(
                  hintText: '粘贴脚本内容...',
                  hintStyle: TextStyle(color: Colors.white54),
                  filled: true,
                  fillColor: Colors.white24,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child:
                        const Text('取消', style: TextStyle(color: Colors.white)),
                  ),
                  TextButton(
                    onPressed: () {
                      scriptProvider.importScript(controller.text);
                      Navigator.pop(context);
                    },
                    child:
                        const Text('确定', style: TextStyle(color: Colors.white)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ).then((_) {
      controller.dispose();
    });
  }
}
