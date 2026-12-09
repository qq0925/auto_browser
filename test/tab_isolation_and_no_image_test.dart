import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:auto_browser/models/browser_tab.dart';
import 'package:auto_browser/models/download_task.dart';
import 'package:auto_browser/models/script.dart';
import 'package:auto_browser/providers/browser_provider.dart';
import 'package:auto_browser/providers/download_provider.dart';
import 'package:auto_browser/providers/script_provider.dart';
import 'package:auto_browser/services/app_update_service.dart';
import 'package:auto_browser/services/background_keep_alive_service.dart';
import 'package:auto_browser/services/cookie_service.dart';
import 'package:auto_browser/services/long_screenshot_service.dart';
import 'package:auto_browser/services/media_sniffer_service.dart';
import 'package:auto_browser/services/script_executor.dart';
import 'package:auto_browser/widgets/add_script_dialog.dart';
import 'package:auto_browser/widgets/bookmarks_history_dialog.dart';
import 'package:auto_browser/widgets/browser_settings_dialog.dart';
import 'package:auto_browser/widgets/browser_view.dart';
import 'package:auto_browser/widgets/download_manager_dialog.dart';
import 'package:auto_browser/widgets/page_info_dialog.dart';
import 'package:auto_browser/widgets/right_script_panel.dart';
import 'package:auto_browser/widgets/update_check_dialog.dart';
import 'package:auto_browser/widgets/url_search_overlay.dart';
import 'package:auto_browser/widgets/window_settings_dialog.dart';

/// 轻量级模拟 WebView 控制器：记录 setSettings 与 JS 注入行为
class _FakeWebViewController implements InAppWebViewController {
  final List<InAppWebViewSettings> appliedSettings = [];
  final List<String> evaluatedSources = [];
  final List<UserScript> addedUserScripts = [];
  final List<UserScript> removedUserScripts = [];
  int reloadCount = 0;

  dynamic Function(String source)? onEvaluateJavascript;

  @override
  Future<void> setSettings({required InAppWebViewSettings settings}) async {
    appliedSettings.add(settings);
  }

  @override
  Future<void> addUserScript({required UserScript userScript}) async {
    addedUserScripts.add(userScript);
  }

  @override
  Future<bool> removeUserScript({required UserScript userScript}) async {
    removedUserScripts.add(userScript);
    return true;
  }

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    evaluatedSources.add(source);
    if (onEvaluateJavascript != null) {
      return onEvaluateJavascript!(source);
    }
    return null;
  }

  @override
  Future<void> reload() async {
    reloadCount++;
  }

  @override
  Future<WebUri?> getUrl() async => WebUri('https://example.com/game');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('多标签并发执行隔离与无图模式测试', () {
    test('ScriptProvider 并发执行多标签时变量表、延迟、循环次数与暂停互不污染', () async {
      final scriptProvider = ScriptProvider();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final ctrlA = _FakeWebViewController()
        ..onEvaluateJavascript = (src) {
          if (src.contains('window._auokVars')) return null;
          if (src.contains('document.body') || src.contains('innerText')) {
            return '角色甲';
          }
          return '角色甲';
        };
      final ctrlB = _FakeWebViewController()
        ..onEvaluateJavascript = (src) {
          if (src.contains('window._auokVars')) return null;
          if (src.contains('document.body') || src.contains('innerText')) {
            return '角色乙';
          }
          return '角色乙';
        };

      final tabA = BrowserTab(id: 'tab_a', controller: ctrlA, title: '窗口A');
      final tabB = BrowserTab(id: 'tab_b', controller: ctrlB, title: '窗口B');

      // 为 tabA 导入 2 次循环、极速模式、5ms 延迟；为 tabB 导入 1 次循环、稳定模式、15ms 延迟
      final configA = jsonEncode([
        {
          '脚本类型': '全局设置',
          '执行延迟': 5,
          '时间单位': '毫秒',
          '循环次数': 2,
          '模式': '极速',
        },
        {
          '脚本类型': '提取文字',
          'CSS选择器': '#role',
          '属性': 'text',
          '变量名': 'roleName',
        },
      ]);
      final configB = jsonEncode([
        {
          '脚本类型': '全局设置',
          '执行延迟': 1,
          '时间单位': '秒',
          '循环次数': 1,
          '模式': '稳定',
        },
        {
          '脚本类型': '提取文字',
          'CSS选择器': '#role',
          '属性': 'text',
          '变量名': 'roleName',
        },
      ]);

      scriptProvider.importScriptToTab(configA, tabA);
      scriptProvider.importScriptToTab(configB, tabB);

      // 校验 importScriptToTab 正确换算时间单位并保留各自运行配置
      expect(tabA.hasCustomExecutionConfig, true);
      expect(tabA.executionDelay, 5);
      expect(tabA.originalLoopCount, 2);
      expect(tabA.executionMode, '极速');

      expect(tabB.hasCustomExecutionConfig, true);
      expect(tabB.executionDelay, 1000); // 1 秒应正确换算为 1000 毫秒
      expect(tabB.originalLoopCount, 1);
      expect(tabB.executionMode, '稳定');

      // 手动将 tabB 改为极速 5ms 以快速完成并发回归测试
      tabB.executionDelay = 5;

      // 切换当前焦点为 tabA 后并发启动 tabA 与 tabB
      scriptProvider.setCurrentTab(tabA);
      final futureA = scriptProvider.startExecution(ctrlA, 0, tabA);
      final futureB = scriptProvider.startExecution(ctrlB, 1, tabB);

      // 并发暂停 tabA，确认不会暂停 tabB
      scriptProvider.pauseExecution(tabA);
      expect(tabA.isPaused, true);
      expect(tabB.isPaused, false);

      await futureB;
      // tabB 应独立完成 1 轮循环与独立变量写入，即使 tabA 仍处于暂停状态
      expect(tabB.completedLoopCount, 1);
      expect(tabB.variables['roleName'], '角色乙');

      // 恢复 tabA 完成全部 2 轮循环
      scriptProvider.resumeExecution(tabA);
      await futureA;

      expect(tabA.completedLoopCount, 2);
      expect(tabA.variables['roleName'], '角色甲');
      expect(tabB.variables['roleName'], '角色乙');

      // 切换 _currentTab 时 ScriptProvider.variables / executionDelay 应隔离展示当前标签页
      scriptProvider.setCurrentTab(tabA);
      expect(scriptProvider.variables['roleName'], '角色甲');
      expect(scriptProvider.originalLoopCount, 2);
      expect(scriptProvider.executionMode, '极速');

      scriptProvider.setCurrentTab(tabB);
      expect(scriptProvider.variables['roleName'], '角色乙');
      expect(scriptProvider.originalLoopCount, 1);
      expect(scriptProvider.executionMode, '稳定');

      // exportScript 应导出当前标签页真实独立参数（1 秒）
      final exported = jsonDecode(scriptProvider.exportScript()) as List;
      expect(exported.first['脚本类型'], '全局设置');
      expect(exported.first['循环次数'], 1);
      expect(exported.first['模式'], '稳定');

      scriptProvider.dispose();
    });

    test('BrowserProvider 全局无图模式持久化及单标签覆盖优先级', () async {
      final browser = BrowserProvider();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final ctrl0 = _FakeWebViewController();
      final ctrl1 = _FakeWebViewController();
      browser.tabs.first.setController(ctrl0);
      await browser.addTab(initialUrl: 'https://example.com/2');
      browser.tabs[1].setController(ctrl1);

      expect(browser.isNoImageMode, false);
      expect(browser.isNoImageForTab(browser.tabs[0]), false);
      expect(browser.isNoImageForTab(browser.tabs[1]), false);

      // 单标签覆盖关闭：即使后续开启全局无图模式，tab[1] 仍应强制关闭
      await browser.updateTabCustomSettings(
        1,
        '强制有图',
        null,
        noImageMode: false,
        updateNoImageMode: true,
      );

      // 开启全局无图模式
      browser.toggleNoImageMode(true);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(browser.isNoImageMode, true);
      expect(browser.isNoImageForTab(browser.tabs[0]), true);
      expect(browser.isNoImageForTab(browser.tabs[1]), false);

      // tab[0]（跟随全局）应下发 blockNetworkImage=true 并注入隐藏背景图样式；tab[1] 不受全局影响
      expect(
        ctrl0.appliedSettings.any((s) => s.blockNetworkImage == true),
        true,
      );
      expect(
        ctrl0.evaluatedSources.any((src) => src.contains('_auok_no_image_style')),
        true,
      );

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('browser_no_image_mode'), true);

      // 单标签恢复为跟随全局（null）后，将立即继承当前全局 true
      await browser.updateTabCustomSettings(
        1,
        '恢复继承',
        null,
        noImageMode: null,
        updateNoImageMode: true,
      );
      expect(browser.tabs[1].noImageMode, isNull);
      expect(browser.isNoImageForTab(browser.tabs[1]), true);

      browser.dispose();
    });

    testWidgets('BrowserSettingsDialog 与 WindowSettingsDialog 无图模式交互正常',
        (WidgetTester tester) async {
      final browser = BrowserProvider();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

      await tester.pumpWidget(
        ChangeNotifierProvider<BrowserProvider>.value(
          value: browser,
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => Column(
                  children: [
                    ElevatedButton(
                      onPressed: () => showDialog(
                        context: context,
                        builder: (_) => ChangeNotifierProvider.value(
                          value: browser,
                          child: const BrowserSettingsDialog(),
                        ),
                      ),
                      child: const Text('打开全局设置'),
                    ),
                    ElevatedButton(
                      onPressed: () => showDialog(
                        context: context,
                        builder: (_) => ChangeNotifierProvider.value(
                          value: browser,
                          child: const WindowSettingsDialog(tabIndex: 0),
                        ),
                      ),
                      child: const Text('打开窗口设置'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      // 1. 打开全局设置并切换无图模式开关
      await tester.tap(find.text('打开全局设置'));
      await tester.pumpAndSettle();

      final noImgTile = find.text('无图模式（全局）');
      await tester.ensureVisible(noImgTile);
      expect(noImgTile, findsOneWidget);
      await tester.tap(noImgTile);
      await tester.pumpAndSettle();

      expect(browser.isNoImageMode, true);
      Navigator.of(tester.element(noImgTile)).pop();
      await tester.pumpAndSettle();

      // 2. 打开单窗口设置，将无图模式改为“关闭”并应用
      await tester.tap(find.text('打开窗口设置'));
      await tester.pumpAndSettle();

      final dropdown = find.text('跟随总设置（当前：开启）');
      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();

      await tester.tap(find.text('关闭（当前标签正常加载图片）').last);
      await tester.pumpAndSettle();

      await tester.tap(find.text('应用(窗口1)'));
      await tester.pumpAndSettle();

      expect(browser.tabs[0].noImageMode, false);
      expect(browser.isNoImageForTab(browser.tabs[0]), false);

      // 3. 再次打开窗口设置并点击“恢复默认”+“应用”，应重置为跟随总设置（null -> true）
      await tester.tap(find.text('打开窗口设置'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('恢复默认'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('应用(窗口1)'));
      await tester.pumpAndSettle();

      expect(browser.tabs[0].noImageMode, isNull);
      expect(browser.isNoImageForTab(browser.tabs[0]), true);

      browser.dispose();
    });

    test('ScriptProvider 运行与暂停期间拦截脚本与运行参数修改，空闲标签页不受影响', () async {
      final scriptProvider = ScriptProvider();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final ctrlA = _FakeWebViewController()
        ..onEvaluateJavascript = (src) => 'ok';
      final tabA = BrowserTab(id: 'tab_lock_a', controller: ctrlA, title: '运行中');
      final tabB = BrowserTab(id: 'tab_lock_b', title: '空闲页');

      scriptProvider.importScriptToTab(
        jsonEncode([
          {
            '脚本类型': '全局设置',
            '执行延迟': 10,
            '时间单位': '毫秒',
            '循环次数': 0,
            '模式': '极速',
          },
          {
            '脚本类型': '延时脚本',
            '延迟时间': 50,
            '时间单位': '毫秒',
          },
        ]),
        tabA,
      );
      scriptProvider.setCurrentTab(tabA);

      // 启动执行后立即暂停，模拟运行/暂停中误修改
      final execFuture = scriptProvider.startExecution(ctrlA, 0, tabA);
      scriptProvider.pauseExecution(tabA);
      expect(tabA.isExecutingScript, true);
      expect(tabA.isPaused, true);

      // 尝试在暂停期增删改、切换启用状态、清空及修改循环次数/延迟/模式，应全部被拦截
      scriptProvider.addScript(Script(type: '刷新网页', params: {}));
      scriptProvider.insertScript(0, Script(type: '刷新网页', params: {}));
      scriptProvider.removeScript(0);
      scriptProvider.toggleScriptEnabled(0, false);
      scriptProvider.updateScript(0, Script(type: '刷新网页', params: {}));
      scriptProvider.setExecutionDelay(999);
      scriptProvider.setExecutionMode('稳定');
      scriptProvider.setLoopCount(3);
      scriptProvider.importScript('[]');
      scriptProvider.importScriptToTab('[]', tabA);
      scriptProvider.clearScripts();

      expect(tabA.scripts.length, 1);
      expect(tabA.scripts.first.type, '延时脚本');
      expect(tabA.scripts.first.isEnabled, true);
      expect(tabA.executionDelay, 10);
      expect(tabA.executionMode, '极速');
      expect(tabA.originalLoopCount, 0);

      // 切换到空闲标签页 B，应可正常编辑而不受运行中的 A 影响
      scriptProvider.setCurrentTab(tabB);
      scriptProvider.addScript(Script(type: '刷新网页', params: {}));
      expect(tabB.scripts.length, 1);

      // 停止标签页 A 后恢复可编辑
      scriptProvider.setCurrentTab(tabA);
      scriptProvider.stopExecution(tabA);
      await execFuture;

      expect(tabA.isExecutingScript, false);
      scriptProvider.setLoopCount(3);
      scriptProvider.addScript(Script(type: '刷新网页', params: {}));
      expect(tabA.originalLoopCount, 3);
      expect(tabA.scripts.length, 2);

      scriptProvider.dispose();
    });

    testWidgets('RightScriptPanel 在暂停状态下拦截点击编辑/长按菜单/添加/全局设置并弹出提示',
        (WidgetTester tester) async {
      final browser = BrowserProvider();
      final scriptProvider = ScriptProvider();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

      final tab = browser.tabs.first;
      tab.scripts.add(Script(type: '点击文字', params: {'点击文本': '测试'}));
      tab.isExecutingScript = true;
      tab.isPaused = true;
      scriptProvider.setCurrentTab(tab);

      int addCalled = 0;
      int globalCalled = 0;

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<BrowserProvider>.value(value: browser),
            ChangeNotifierProvider<ScriptProvider>.value(value: scriptProvider),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 260,
                height: 600,
                child: RightScriptPanel(
                  onAddScript: () => addCalled++,
                  onGlobalSettings: () => globalCalled++,
                  onExecute: () {},
                  onLoad: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 点击全局设置与添加脚本应被拦截并弹提示
      await tester.tap(find.text('添加脚本'));
      await tester.pump();
      expect(addCalled, 0);
      expect(find.text('脚本已暂停，请先点击「停止」后再修改脚本或设置'), findsOneWidget);

      await tester.tap(find.text('极速'));
      await tester.pump();
      expect(globalCalled, 0);

      // 点击与长按列表项不应弹出编辑对话框或长按菜单
      await tester.tap(find.text('点击文字'));
      await tester.pump();
      expect(find.text('删除'), findsNothing);

      await tester.longPress(find.text('点击文字'));
      await tester.pump();
      expect(find.text('在前插入新脚本'), findsNothing);

      // 停止后恢复触发
      tab.isExecutingScript = false;
      tab.isPaused = false;
      await tester.tap(find.text('添加脚本'));
      await tester.pump();
      expect(addCalled, 1);

      browser.dispose();
      scriptProvider.dispose();
    });

    test('回归：录制脚本正则与全局设置包解析剥离及子脚本目标路径保留', () async {
      SharedPreferences.setMockInitialValues({});
      final scriptProvider = ScriptProvider();
      addTearDown(scriptProvider.dispose);
      await scriptProvider.ensureInitialized();

      // 1. 录制脚本中的 RegExp 必须是双反斜杠 \\s+，不能出现四重反斜杠
      expect(ScriptProvider.recordingJs.contains(r"new RegExp('\\s+')"), isTrue);
      expect(
        ScriptProvider.recordingJs.contains(r"new RegExp('\\\\s+')"),
        isFalse,
      );

      // 2. parseScriptPackage 应剥离「全局设置」条目并提取配置与脚本正文
      final packageJson = jsonEncode([
        {'脚本类型': '全局设置', '执行延迟': 2, '时间单位': '秒', '循环次数': 5, '模式': '稳定'},
        {'脚本类型': '执行本地脚本集', '脚本集': 'sub/next.json'},
      ]);
      final parsed = scriptProvider.parseScriptPackage(packageJson);
      expect(parsed.hasConfig, isTrue);
      expect(parsed.delayMs, 2000);
      expect(parsed.delayUnitLabel, '秒');
      expect(parsed.loopCount, 5);
      expect(parsed.mode, '稳定');
      expect(parsed.scripts.length, 1);
      expect(parsed.scripts.first.type, '执行本地脚本集');
      expect(parsed.scripts.first.targetScriptPath, 'sub/next.json');

      // 3. ExecutionState 栈帧完整保存并支持恢复父脚本运行参数
      final state = ExecutionState(
        scripts: parsed.scripts,
        currentScriptIndex: 0,
        remainingLoopCount: 5,
        originalLoopCount: 5,
        executionDelay: 2000,
        delayTimeUnit: '秒',
        executionMode: '稳定',
        hasCustomExecutionConfig: true,
      );
      expect(state.originalLoopCount, 5);
      expect(state.executionDelay, 2000);
      expect(state.delayTimeUnit, '秒');
      expect(state.executionMode, '稳定');
      expect(state.hasCustomExecutionConfig, isTrue);
    });

    test('回归：DownloadProvider 并发同名任务路径去重、唯一 ID 与暂停状态保持', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('ab_dl_test_');
      const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
        return tempDir.path;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final downloadProvider = DownloadProvider();
      addTearDown(downloadProvider.dispose);
      await downloadProvider.ensureInitialized();

      final task1 = await downloadProvider.addTask(
        url: 'https://example.com/archive.zip',
        customFileName: 'archive.zip',
        autoStart: false,
      );
      final task2 = await downloadProvider.addTask(
        url: 'https://example.com/archive.zip',
        customFileName: 'archive.zip',
        autoStart: false,
      );

      expect(task1.id, isNot(equals(task2.id)));
      expect(task1.filePath, isNot(equals(task2.filePath)));
      expect(task2.fileName, contains('(1)'));

      await downloadProvider.pauseTask(task1.id);
      expect(task1.status, DownloadStatus.paused);
    });

    testWidgets('回归：UrlSearchOverlay 展示最近10条去重历史且支持点击直达与筛选',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final browser = BrowserProvider();
      addTearDown(browser.dispose);
      await tester.runAsync(() => browser.ensureInitialized());

      // 构造 12 条历史记录（含 1 条重复 URL）
      for (int i = 1; i <= 12; i++) {
        browser.addToHistory('https://site$i.example.com', '站点$i');
      }
      browser.addToHistory('https://site12.example.com', '站点12');

      String? submitted;
      await tester.pumpWidget(
        ChangeNotifierProvider<BrowserProvider>.value(
          value: browser,
          child: MaterialApp(
            home: UrlSearchOverlay(
              initialUrl: 'https://current.example.com',
              onSubmitted: (val) => submitted = val,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 默认在列表区展示最近 10 条去重历史（site12..site3），不展示更早的 site2/site1
      expect(find.text('最近访问'), findsOneWidget);
      expect(find.text('站点12'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('站点3'),
        200,
        scrollable: find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ),
      );
      expect(find.text('站点3'), findsOneWidget);
      expect(find.text('站点2'), findsNothing);
      expect(find.text('站点1'), findsNothing);

      // 输入筛选关键字时应实时过滤
      await tester.enterText(find.byType(TextField), 'site5');
      await tester.pumpAndSettle();
      expect(find.text('匹配历史记录'), findsOneWidget);
      expect(find.text('站点5'), findsOneWidget);
      expect(find.text('站点12'), findsNothing);

      // 点击历史记录直接提交跳转
      await tester.tap(find.text('站点5'));
      await tester.pump();
      expect(submitted, 'https://site5.example.com');
      // 消耗掉 addToHistory 的 1200ms 防抖保存定时器
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('回归：AddScriptDialog 嵌套层级序号角标保持紧凑固定高度不纵向拉伸',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final browser = BrowserProvider();
      final scriptProvider = ScriptProvider();
      addTearDown(browser.dispose);
      addTearDown(scriptProvider.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<BrowserProvider>.value(value: browser),
            ChangeNotifierProvider<ScriptProvider>.value(value: scriptProvider),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: AddScriptDialog(isNested: true, nestingLevel: 2),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final badgeFinder = find.text('2');
      expect(badgeFinder, findsOneWidget);
      final badgeBox = tester.renderObject<RenderBox>(badgeFinder);
      final containerFinder = find.ancestor(
        of: badgeFinder,
        matching: find.byType(Container),
      );
      final containerBox =
          tester.renderObject<RenderBox>(containerFinder.first);
      expect(containerBox.size.height, lessThanOrEqualTo(24.0));
      expect(badgeBox.size.height, lessThanOrEqualTo(22.0));
    });

    test('回归：BackgroundKeepAliveService 多窗口执行计数与总开关联动', () async {
      BackgroundKeepAliveService.resetForTest();
      expect(BackgroundKeepAliveService.isEnabled, isTrue);
      expect(BackgroundKeepAliveService.isKeepAliveActive, isFalse);

      // 无执行任务时不会激活保活
      await BackgroundKeepAliveService.syncExecutionCount(0);
      expect(BackgroundKeepAliveService.isKeepAliveActive, isFalse);

      // 多窗口并发启动后激活保活，完全归零后自动退出保活
      await BackgroundKeepAliveService.syncExecutionCount(1);
      expect(BackgroundKeepAliveService.isKeepAliveActive, isTrue);
      await BackgroundKeepAliveService.syncExecutionCount(2);
      expect(BackgroundKeepAliveService.isKeepAliveActive, isTrue);

      // 关闭总开关时即使仍有任务运行也立即停用保活
      await BackgroundKeepAliveService.setEnabled(false);
      expect(BackgroundKeepAliveService.isKeepAliveActive, isFalse);

      // 重开开关且任务仍在运行则恢复激活；任务全部结束后停止
      await BackgroundKeepAliveService.setEnabled(true);
      expect(BackgroundKeepAliveService.isKeepAliveActive, isTrue);
      await BackgroundKeepAliveService.syncExecutionCount(0);
      expect(BackgroundKeepAliveService.isKeepAliveActive, isFalse);
    });

    test('回归：LongScreenshotService 多帧拼接、安全命名与超长高度缩放保护', () async {
      TestWidgetsFlutterBinding.ensureInitialized();

      // 1. 验证文件名安全过滤
      final name = LongScreenshotService.buildFileName(pageTitle: '测试/页:名*?<>|');
      expect(name.startsWith('auok_longshot_'), isTrue);
      expect(name.endsWith('.png'), isTrue);
      expect(name.contains(':'), isFalse);
      expect(name.contains('/'), isFalse);

      // 2. 构建两帧 100x200 图像并按第1帧全量(200px) + 第2帧底部增量(120px)拼接成 100x320 PNG
      Future<ui.Image> makeSolidImage(int w, int h, Color color) async {
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        canvas.drawRect(
          ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
          ui.Paint()..color = color,
        );
        final pic = recorder.endRecording();
        final img = await pic.toImage(w, h);
        pic.dispose();
        return img;
      }

      final img1 = await makeSolidImage(100, 200, Colors.blue);
      final img2 = await makeSolidImage(100, 200, Colors.green);
      addTearDown(() {
        img1.dispose();
        img2.dispose();
      });

      final merged = await LongScreenshotService.stitchSlices([
        CapturedSlice(image: img1, srcTopPx: 0, sliceHeightPx: 200),
        CapturedSlice(image: img2, srcTopPx: 80, sliceHeightPx: 120),
      ]);
      expect(merged, isNotNull);
      expect(merged!.width, 100);
      expect(merged.height, 320);
      expect(merged.frameCount, 2);
      // PNG 文件头魔数检查
      expect(merged.pngBytes.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);

      // 3. 验证超长纹理自动缩放保护（总高 15000px > maxCanvasHeightPx=12000 时等比限高）
      final imgLarge = await makeSolidImage(200, 3000, Colors.red);
      addTearDown(imgLarge.dispose);
      final hugeResult = await LongScreenshotService.stitchSlices([
        for (int i = 0; i < 5; i++)
          CapturedSlice(image: imgLarge, srcTopPx: 0, sliceHeightPx: 3000),
      ]);
      expect(hugeResult, isNotNull);
      expect(
        hugeResult!.height,
        lessThanOrEqualTo(LongScreenshotService.maxCanvasHeightPx),
      );
      expect(hugeResult.width, lessThan(200));
    });

    test('回归：无图模式动态切换同步 addUserScript/removeUserScript 且含首帧透明占位 CSS',
        () async {
      final browser = BrowserProvider();
      addTearDown(browser.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final ctrl = _FakeWebViewController();
      await browser.applyNoImageModeToController(ctrl, true);
      expect(ctrl.addedUserScripts.length, 1);
      expect(
        ctrl.addedUserScripts.first.injectionTime,
        UserScriptInjectionTime.AT_DOCUMENT_START,
      );
      expect(
        BrowserProvider.buildNoImageModeJs(),
        contains('data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7'),
      );

      await browser.applyNoImageModeToController(ctrl, false);
      expect(ctrl.removedUserScripts.isNotEmpty, isTrue);
      expect(ctrl.evaluatedSources.last, contains('data-auok-noimg-src'));
    });

    test('回归：LongScreenshotService 支持横纵二维网格全景拼接', () async {
      TestWidgetsFlutterBinding.ensureInitialized();

      Future<ui.Image> makeSolidImage(int w, int h, Color color) async {
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        canvas.drawRect(
          ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
          ui.Paint()..color = color,
        );
        final pic = recorder.endRecording();
        final img = await pic.toImage(w, h);
        pic.dispose();
        return img;
      }

      final r0c0 = await makeSolidImage(100, 120, Colors.blue);
      final r0c1 = await makeSolidImage(100, 120, Colors.orange);
      final r1c0 = await makeSolidImage(100, 120, Colors.green);
      final r1c1 = await makeSolidImage(100, 120, Colors.purple);
      addTearDown(() {
        r0c0.dispose();
        r0c1.dispose();
        r1c0.dispose();
        r1c1.dispose();
      });

      final merged = await LongScreenshotService.stitchSlices([
        CapturedSlice(
          image: r0c0,
          srcTopPx: 0,
          sliceHeightPx: 120,
          srcLeftPx: 0,
          sliceWidthPx: 100,
          dstLeftPx: 0,
          dstTopPx: 0,
        ),
        CapturedSlice(
          image: r0c1,
          srcTopPx: 0,
          sliceHeightPx: 120,
          srcLeftPx: 40,
          sliceWidthPx: 60,
          dstLeftPx: 100,
          dstTopPx: 0,
        ),
        CapturedSlice(
          image: r1c0,
          srcTopPx: 50,
          sliceHeightPx: 70,
          srcLeftPx: 0,
          sliceWidthPx: 100,
          dstLeftPx: 0,
          dstTopPx: 120,
        ),
        CapturedSlice(
          image: r1c1,
          srcTopPx: 50,
          sliceHeightPx: 70,
          srcLeftPx: 40,
          sliceWidthPx: 60,
          dstLeftPx: 100,
          dstTopPx: 120,
        ),
      ]);

      expect(merged, isNotNull);
      expect(merged!.width, 160);
      expect(merged.height, 190);
      expect(merged.frameCount, 4);
    });

    test('变量计算器：支持四则运算优先级、正则提取与正则替换', () {
      expect(ScriptExecutor.evaluateMathExpression('(2 + 3) * 4 - 5 / 2'),
          closeTo(17.5, 1e-9));
      expect(() => ScriptExecutor.evaluateMathExpression('10 / 0'),
          throwsFormatException);

      final mathOutcome = ScriptExecutor.computeVariableOperation(
        operationMode: '四则运算',
        inputText: '(10 + 5) / 4',
        decimals: 2,
      );
      expect(mathOutcome.success, isTrue);
      expect(mathOutcome.value, '3.75');

      final extractOutcome = ScriptExecutor.computeVariableOperation(
        operationMode: '正则提取',
        inputText: '当前订单编号: SN-987654，状态正常',
        pattern: r'SN-(\d+)',
      );
      expect(extractOutcome.success, isTrue);
      expect(extractOutcome.value, '987654');

      final replaceOutcome = ScriptExecutor.computeVariableOperation(
        operationMode: '正则替换',
        inputText: '¥ 1,299 元',
        pattern: r'[^\d]',
        replacement: '',
      );
      expect(replaceOutcome.success, isTrue);
      expect(replaceOutcome.value, '1299');
    });

    test('群控多开：同步脚本配置到多个窗口及批量开始/暂停/停止隔离生效', () async {
      final sp = ScriptProvider();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final tab1 = BrowserTab(id: 't1', url: 'https://example.com/1')
        ..controller = _FakeWebViewController();
      final tab2 = BrowserTab(id: 't2', url: 'https://example.com/2')
        ..controller = _FakeWebViewController();
      final tab3 = BrowserTab(id: 't3', url: 'https://example.com/3')
        ..controller = _FakeWebViewController();

      tab1.scripts = [
        Script(
          type: '间隔时间',
          params: {'时间间隔-秒': 5},
        ),
      ];
      tab1.executionDelay = 300;
      tab1.delayTimeUnit = '毫秒';
      tab1.originalLoopCount = 3;
      tab1.executionMode = '稳定';
      tab1.hasCustomExecutionConfig = true;
      tab1.scriptFilePath = 'daily_checkin.zds';

      final synced = sp.cloneScriptsAndConfigToTabs(
        sourceTab: tab1,
        targetTabs: [tab1, tab2, tab3],
        copyExecutionConfig: true,
      );
      expect(synced, 2);
      expect(tab2.scripts.length, 1);
      expect(tab3.scripts.length, 1);
      expect(tab2.executionDelay, 300);
      expect(tab2.originalLoopCount, 3);
      expect(tab2.executionMode, '稳定');
      expect(tab2.scriptFilePath, 'daily_checkin.zds');

      final started = sp.startBatchExecution([tab1, tab2], [tab1, tab2, tab3]);
      expect(started, 2);
      expect(tab1.isExecutingScript, isTrue);
      expect(tab2.isExecutingScript, isTrue);
      expect(tab3.isExecutingScript, isFalse);

      final paused = sp.pauseOrResumeBatch([tab1, tab2, tab3], pause: true);
      expect(paused, 2);
      expect(tab1.isPaused, isTrue);
      expect(tab2.isPaused, isTrue);

      final stopped = sp.stopBatchExecution([tab1, tab2, tab3]);
      expect(stopped, 2);
      expect(tab1.isExecutingScript, isFalse);
      expect(tab2.isExecutingScript, isFalse);
    });

    test('全局静音、单窗口覆写与定时任务时刻解析及媒体 URL 识别', () async {
      final bp = BrowserProvider();
      addTearDown(bp.dispose);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final tabA = bp.tabs.first;
      await bp.toggleGlobalMute(true);
      expect(bp.isGlobalMuted, isTrue);
      expect(bp.isMutedForTab(tabA), isTrue);

      tabA.isMuted = false;
      expect(bp.isMutedForTab(tabA), isFalse);
      tabA.isMuted = null;
      await bp.toggleTabMute(tabA);
      expect(bp.isMutedForTab(tabA), isFalse);

      // 每日定时解析（未过目标时刻当天触发，已过则顺延至次日）
      final now = DateTime(2026, 5, 1, 10, 30, 0);
      final later = BrowserTab.computeNextDailyTrigger('23:59:59', now);
      expect(later, DateTime(2026, 5, 1, 23, 59, 59));
      final passed = BrowserTab.computeNextDailyTrigger('08:00:00', now);
      expect(passed, DateTime(2026, 5, 2, 8, 0, 0));
      expect(BrowserTab.computeNextDailyTrigger('99:00:00', now), isNull);

      // 音视频嗅探正则判定
      expect(MediaSnifferService.isMediaUrl('https://cdn.example.com/v/a.mp4'),
          isTrue);
      expect(
          MediaSnifferService.isMediaUrl(
              'https://live.example.com/hls/index.m3u8?token=123'),
          isTrue);
      expect(MediaSnifferService.isMediaUrl('https://example.com/logo.png'),
          isFalse);
      expect(MediaSnifferService.isMediaUrl('data:video/mp4;base64,AAA'),
          isFalse);
    });

    test('Cookie 全部账号存档备份导出与导入合并', () async {
      final sampleBackup = jsonEncode({
        '主账号': {
          'profileName': '主账号',
          'domain': 'example.com',
          'createdAt': '2026-05-01T00:00:00Z',
          'cookies': [
            {'name': 'sid', 'value': 'abc123', 'domain': '.example.com'},
          ],
        },
        '测试小号': {
          'profileName': '测试小号',
          'domain': 'example.com',
          'createdAt': '2026-05-01T01:00:00Z',
          'cookies': [
            {'name': 'sid', 'value': 'xyz789', 'domain': '.example.com'},
          ],
        },
      });

      final imported = await CookieService.importProfilesBackupJson(sampleBackup);
      expect(imported, 2);

      final exportedRaw = await CookieService.exportAllProfilesBackupJson();
      final decoded = jsonDecode(exportedRaw) as Map<String, dynamic>;
      expect(decoded.keys, containsAll(['主账号', '测试小号']));
    });

    testWidgets('PageInfoDialog 展示源码/Console日志/视频嗅探三标签且 WindowSettingsDialog 支持静音与定时',
        (tester) async {
      final tab = BrowserTab(
        id: 'diag_tab',
        url: 'https://example.com/video',
        title: '测试视频页',
      )
        ..addConsoleLog('ERROR', 'ReferenceError: foo is not defined')
        ..addConsoleLog('LOG', 'player ready')
        ..addDetectedMedia('https://cdn.example.com/movie.m3u8');

      await tester.pumpWidget(
        MaterialApp(
          home: PageInfoDialog(
            title: tab.title,
            url: tab.url,
            controller: null,
            tab: tab,
            initialTabIndex: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Console 日志 (2)'), findsOneWidget);
      expect(find.text('视频嗅探 (1)'), findsOneWidget);
      expect(find.text('ReferenceError: foo is not defined'), findsOneWidget);

      await tester.tap(find.text('视频嗅探 (1)'));
      await tester.pumpAndSettle();
      expect(find.text('https://cdn.example.com/movie.m3u8'), findsOneWidget);

      final bp = BrowserProvider();
      addTearDown(bp.dispose);
      final sp = ScriptProvider();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<BrowserProvider>.value(value: bp),
            ChangeNotifierProvider<ScriptProvider>.value(value: sp),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: WindowSettingsDialog(tabIndex: 0),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('静音模式'), findsOneWidget);
      expect(find.text('定时计划任务'), findsOneWidget);
    });

    test('内置教程页与基准测试页跳转识别不误拦外部站点且支持三端静态资产映射', () {
      expect(BrowserView.resolveBuiltinAssetName('file:///test_page.html'),
          'test_page.html');
      expect(BrowserView.resolveBuiltinAssetName('test_page.html'),
          'test_page.html');
      expect(BrowserView.resolveBuiltinAssetName('file:///guide.html#section1'),
          'guide.html');
      expect(
          BrowserView.resolveBuiltinAssetName(
              'https://example.com/test_page.html'),
          isNull);
      expect(BrowserView.resolveBuiltinAssetName('https://example.com/'),
          isNull);
      expect(
          BrowserView.shouldPreserveVirtualAssetUrl(
              'file:///guide.html', 'about:blank'),
          isTrue);
      expect(
          BrowserView.shouldPreserveVirtualAssetUrl(
              'file:///test_page.html', ''),
          isTrue);
      expect(
          BrowserView.shouldPreserveVirtualAssetUrl(
              'file:///guide.html', 'data:text/html;charset=utf-8;base64,AAA'),
          isTrue);
      expect(
          BrowserView.shouldPreserveVirtualAssetUrl(
              'file:///guide.html', 'https://example.com'),
          isFalse);
    });

    test('长截图拼接对透明底层切片自动填充不透明日间白底防止变黑变夜间', () async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      // 模拟未声明 CSS background 的透明背景网页截图切片
      canvas.drawRect(
        const ui.Rect.fromLTWH(0, 0, 10, 10),
        ui.Paint()..color = const ui.Color(0x00000000),
      );
      final pic = recorder.endRecording();
      final transparentSlice = await pic.toImage(20, 20);
      pic.dispose();
      addTearDown(transparentSlice.dispose);

      final stitched = await LongScreenshotService.stitchSlices([
        CapturedSlice(
          image: transparentSlice,
          srcTopPx: 0,
          sliceHeightPx: 20,
        ),
      ]);
      expect(stitched, isNotNull);

      final codec = await ui.instantiateImageCodec(stitched!.pngBytes);
      final frame = await codec.getNextFrame();
      codec.dispose();
      addTearDown(frame.image.dispose);

      final rgba =
          await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      expect(rgba, isNotNull);
      // 左上角像素应为不透明纯白 (255, 255, 255, 255)
      expect(rgba!.getUint8(0), 255);
      expect(rgba.getUint8(1), 255);
      expect(rgba.getUint8(2), 255);
      expect(rgba.getUint8(3), 255);
    });

    testWidgets('PageInfoDialog 支持 HTML 源码逐行缩进格式化及窄屏 PC 完整展示 Console 标签',
        (tester) async {
      const compactHtml =
          '<html lang="zh-CN"><head> <meta charset="UTF-8"> <title>登录 - 帝皇</title> </head><body><div><p>内容</p></div></body></html>';
      final formatted = PageInfoDialog.formatHtmlSource(compactHtml);
      expect(formatted, contains('\n  <head>\n    <meta charset="UTF-8">'));
      expect(formatted, contains('\n    <title>登录 - 帝皇</title>\n  </head>'));

      // 模拟可拖动 PC 窗口收窄至 360px 时三标签与 Console 工具栏零溢出截断
      await tester.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tab = BrowserTab(id: 'pc_narrow', url: 'https://example.com')
        ..addConsoleLog('LOG', 'hello world');
      await tester.pumpWidget(
        MaterialApp(
          home: PageInfoDialog(
            title: '测试页',
            url: tab.url,
            controller: null,
            tab: tab,
            initialTabIndex: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Console 日志 (1)'), findsOneWidget);
      expect(find.text('hello world'), findsOneWidget);

      // 切换回「页面源码」标签页，验证源码编辑器的 Scrollbar 与 TextField 正确绑定且无 ScrollPosition 异常
      await tester.tap(find.text('页面源码'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    test('AppUpdateService 版本号比较、平台下载解析与忽略版本跳过校验', () async {
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.2.0',
          currentBuildNumber: 32,
          remoteVersion: '1.2.1',
          remoteBuildNumber: 33,
        ),
        isTrue,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.2.0',
          currentBuildNumber: 32,
          remoteVersion: '1.2.0',
          remoteBuildNumber: 33,
        ),
        isTrue,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.2.0',
          currentBuildNumber: 32,
          remoteVersion: '1.2.0',
          remoteBuildNumber: 32,
        ),
        isFalse,
      );

      final manifest = jsonEncode({
        'version': '1.2.1',
        'buildNumber': 33,
        'forceUpdate': false,
        'changelog': '1. 新增启动版本检测\n2. 优化下载体验',
        'platforms': {
          'windows': {
            'downloadUrl': 'https://example.com/auok_1.2.1_x64.msix',
            'fileName': 'auok_1.2.1_x64.msix',
          },
          'android': {
            'downloadUrl': 'https://example.com/auok_1.2.1.apk',
          },
        },
      });

      final fakeClient = _MockJsonHttpClient(200, manifest);
      final res = await AppUpdateService.checkForUpdate(
        client: fakeClient,
        currentVersionOverride: '1.2.0',
        currentBuildOverride: 32,
        platformKey: 'windows',
      );
      expect(res, isNotNull);
      expect(res!.info.downloadUrl, 'https://example.com/auok_1.2.1_x64.msix');
      expect(res.info.fileName, 'auok_1.2.1_x64.msix');

      // 忽略此版本后自动检测跳过，手动检测仍可获取
      await AppUpdateService.ignoreVersion(res.info);
      final skipped = await AppUpdateService.checkForUpdate(
        client: fakeClient,
        currentVersionOverride: '1.2.0',
        currentBuildOverride: 32,
        platformKey: 'windows',
      );
      expect(skipped, isNull);

      final manualRes = await AppUpdateService.checkForUpdate(
        ignoreSkipped: true,
        client: fakeClient,
        currentVersionOverride: '1.2.0',
        currentBuildOverride: 32,
        platformKey: 'windows',
      );
      expect(manualRes, isNotNull);

      // 支持从 update.html 内嵌清单及按官网 files/ 路径自动补全三端直链
      final minimalUpdateHtml = '''
        <html><body>
          <script id="auok-version-data" type="application/json">
            {"version":"1.2.2","buildNumber":34,"changelog":"官方直链兜底"}
          </script>
        </body></html>
      ''';
      final winParsed = AppUpdateService.parseUpdateInfo(
        minimalUpdateHtml,
        platformKey: 'windows',
      );
      final apkParsed = AppUpdateService.parseUpdateInfo(
        minimalUpdateHtml,
        platformKey: 'android',
      );
      final ipaParsed = AppUpdateService.parseUpdateInfo(
        minimalUpdateHtml,
        platformKey: 'ios',
      );
      expect(winParsed?.downloadUrl, 'http://test.txsj.ink/files/auto_browser.exe');
      expect(apkParsed?.downloadUrl, 'http://test.txsj.ink/files/auto_browser.apk');
      expect(ipaParsed?.downloadUrl, 'http://test.txsj.ink/files/auto_browser.ipa');
    });

    testWidgets('UpdateCheckDialog 展示更新日志并在点击立即下载后直接调用内置下载器',
        (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('ab_upd_');
      const pathProviderChannel =
          MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
        return tempDir.path;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final dp = DownloadProvider();
      await dp.ensureInitialized();
      addTearDown(dp.dispose);

      const checkResult = AppUpdateCheckResult(
        currentVersion: '1.2.0',
        currentBuildNumber: 32,
        info: AppUpdateInfo(
          latestVersion: '1.2.1',
          latestBuildNumber: 33,
          forceUpdate: false,
          changelog: '修复若干问题并优化体验',
          downloadUrl: 'http://127.0.0.1:1/auok_1.2.1_x64.msix',
          fileName: 'auok_1.2.1_x64.msix',
        ),
      );

      await tester.pumpWidget(
        ChangeNotifierProvider<DownloadProvider>.value(
          value: dp,
          child: const MaterialApp(
            home: Scaffold(
              body: UpdateCheckDialog(checkResult: checkResult),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('发现新版本 v1.2.1'), findsOneWidget);
      expect(find.text('修复若干问题并优化体验'), findsOneWidget);

      await tester.tap(find.text('立即下载'));
      await tester.pump();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();

      expect(dp.tasks.length, 1);
      expect(dp.tasks.first.url, 'http://127.0.0.1:1/auok_1.2.1_x64.msix');
      expect(dp.tasks.first.fileName, 'auok_1.2.1_x64.msix');
    });

    testWidgets(
        '欢迎页不写入全局历史与最近10条；BrowserTab 记录屏号；书签与历史支持顶部搜索与右滑删除',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final browser = BrowserProvider();
      addTearDown(browser.dispose);
      await tester.runAsync(() => browser.ensureInitialized());

      final tab = BrowserTab(id: 't_welcome');
      expect(tab.lastWelcomePageIndex, 0);
      tab.lastWelcomePageIndex = 1;
      expect(tab.lastWelcomePageIndex, 1);

      // 欢迎页地址不应占用全局历史空间
      browser.addToHistory('file:///welcome.html', '欢迎使用');
      browser.addToHistory('http://test.txsj.ink/welcome.html', '欢迎使用');
      browser.addToHistory('http://test.txsj.ink/welcome_2.html', '欢迎使用');
      browser.addToHistory('about:blank', '空白页');
      expect(browser.history, isEmpty);

      // 添加真实书签和真实历史
      browser.addBookmark('https://flutter.dev', 'Flutter 官网');
      browser.addBookmark('https://pub.dev', 'Dart Pub 包仓库');
      browser.addToHistory('https://example.com/a', '示例站点 Alpha');
      browser.addToHistory('https://example.com/b', '示例站点 Beta');
      expect(browser.history.length, 2);

      await tester.pumpWidget(
        ChangeNotifierProvider<BrowserProvider>.value(
          value: browser,
          child: const MaterialApp(
            home: BookmarksHistoryDialog(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 书签页顶部搜索过滤
      expect(find.text('Flutter 官网'), findsOneWidget);
      expect(find.text('Dart Pub 包仓库'), findsOneWidget);
      await tester.enterText(
          find.widgetWithText(TextField, '搜索书签名称或网址...'), 'pub');
      await tester.pumpAndSettle();
      expect(find.text('Flutter 官网'), findsNothing);
      expect(find.text('Dart Pub 包仓库'), findsOneWidget);

      // 清空搜索后恢复全部书签
      await tester.tap(find.byTooltip('清空搜索'));
      await tester.pumpAndSettle();
      expect(find.text('Flutter 官网'), findsOneWidget);

      // 左滑不应删除（仅支持右滑）
      await tester.drag(find.text('Flutter 官网'), const Offset(-450, 0));
      await tester.pumpAndSettle();
      expect(browser.bookmarks.length, 2);

      // 右滑删除单条书签
      await tester.drag(find.text('Flutter 官网'), const Offset(450, 0));
      await tester.pumpAndSettle();
      expect(browser.bookmarks.length, 1);
      expect(browser.bookmarks.single.title, 'Dart Pub 包仓库');

      // 2. 切换到历史记录标签页测试搜索与右滑删除
      await tester.tap(find.text('历史'));
      await tester.pumpAndSettle();
      expect(find.text('示例站点 Alpha'), findsOneWidget);
      expect(find.text('示例站点 Beta'), findsOneWidget);

      await tester.enterText(
          find.widgetWithText(TextField, '搜索历史记录标题或网址...'), 'beta');
      await tester.pumpAndSettle();
      expect(find.text('示例站点 Alpha'), findsNothing);
      expect(find.text('示例站点 Beta'), findsOneWidget);

      // 右滑删除历史记录
      await tester.drag(find.text('示例站点 Beta'), const Offset(450, 0));
      await tester.pumpAndSettle();
      expect(browser.history.length, 1);
      expect(browser.history.single.title, '示例站点 Alpha');

      // 消耗掉 addToHistory 的防抖持久化定时器
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets(
        '回归：BrowserView 在 Windows 开屏阶段设置 deferWebViewCreation 时延后创建内核不提前抢焦点',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final browser = BrowserProvider();
      final scriptProvider = ScriptProvider();
      addTearDown(browser.dispose);
      addTearDown(scriptProvider.dispose);
      await tester.runAsync(() => browser.ensureInitialized());

      final tab = BrowserTab(id: 't_defer');
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<BrowserProvider>.value(value: browser),
            ChangeNotifierProvider<ScriptProvider>.value(value: scriptProvider),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: BrowserView(
                tab: tab,
                isActive: true,
                deferWebViewCreation: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 开屏延后期间尚未创建 InAppWebView 与 FocusScope，不抢占首帧焦点
      expect(find.byType(InAppWebView), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets(
        '回归：DownloadManagerDialog 缺失文件提示展示与弹窗内部可见 SnackBar',
        (tester) async {
      final taskJson = jsonEncode([
        DownloadTask(
          id: 't_missing',
          url: 'https://example.com/missing.apk',
          fileName: 'missing.apk',
          filePath: '${Directory.systemTemp.path}${Platform.pathSeparator}auok_missing_12345.apk',
          receivedBytes: 1024,
          totalBytes: 1024,
          status: DownloadStatus.completed,
        ).toJson(),
      ]);
      SharedPreferences.setMockInitialValues({'auok_download_tasks_v1': taskJson});

      final dp = DownloadProvider();
      await tester.runAsync(() => dp.ensureInitialized());
      addTearDown(dp.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<DownloadProvider>.value(
          value: dp,
          child: const MaterialApp(
            home: Scaffold(
              body: DownloadManagerDialog(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('文件已被移动或删除'), findsOneWidget);

      await tester.tap(find.byTooltip('打开文件'));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('文件不存在或已被移除'), findsOneWidget);
    });
  });
}

class _MockJsonHttpClient extends http.BaseClient {
  final int statusCode;
  final String body;

  _MockJsonHttpClient(this.statusCode, this.body);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bytes = utf8.encode(body);
    return http.StreamedResponse(Stream<List<int>>.value(bytes), statusCode);
  }
}
