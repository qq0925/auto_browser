import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:auto_browser/models/browser_tab.dart';
import 'package:auto_browser/providers/browser_provider.dart';
import 'package:auto_browser/providers/script_provider.dart';
import 'package:auto_browser/widgets/browser_settings_dialog.dart';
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
  });
}
