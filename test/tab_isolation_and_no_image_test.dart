import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:auto_browser/models/browser_tab.dart';
import 'package:auto_browser/models/download_task.dart';
import 'package:auto_browser/models/script.dart';
import 'package:auto_browser/providers/browser_provider.dart';
import 'package:auto_browser/providers/download_provider.dart';
import 'package:auto_browser/providers/script_provider.dart';
import 'package:auto_browser/services/background_keep_alive_service.dart';
import 'package:auto_browser/widgets/add_script_dialog.dart';
import 'package:auto_browser/widgets/browser_settings_dialog.dart';
import 'package:auto_browser/widgets/right_script_panel.dart';
import 'package:auto_browser/widgets/url_search_overlay.dart';
import 'package:auto_browser/widgets/window_settings_dialog.dart';

/// 轻量级模拟 WebView 控制器：记录 setSettings 与 JS 注入行为
class _FakeWebViewController implements InAppWebViewController {
  final List<InAppWebViewSettings> appliedSettings = [];
  final List<String> evaluatedSources = [];
  int reloadCount = 0;

  dynamic Function(String source)? onEvaluateJavascript;

  @override
  Future<void> setSettings({required InAppWebViewSettings settings}) async {
    appliedSettings.add(settings);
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
      expect(find.text('最近访问 (最多10条)'), findsOneWidget);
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
  });
}
