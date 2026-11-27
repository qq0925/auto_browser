import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:auto_browser/models/browser_tab.dart';
import 'package:auto_browser/models/script.dart';
import 'package:auto_browser/providers/script_provider.dart';
import 'package:auto_browser/widgets/bottom_grid_menu.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('脚本录制 - 点击文字完全匹配与智能多重筛选测试', () {
    late ScriptProvider scriptProvider;
    late BrowserTab testTab;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      scriptProvider = ScriptProvider();
      testTab = BrowserTab(id: 'test_tab');
      scriptProvider.setCurrentTab(testTab);
      scriptProvider.startRecording();
    });

    test('唯一文字元素录制：默认完全匹配且无多个筛选', () {
      final payload = json.encode({
        'text': '登录',
        'index': 1,
        'total': 1,
      });

      scriptProvider.handleScriptMessage('点击文字|$payload');

      expect(testTab.scripts.length, 1);
      final script = testTab.scripts[0];
      expect(script.type, '点击文字');
      expect(script.params['点击文本'], '登录');
      expect(script.params['完全匹配'], true);
      expect(script.params.containsKey('多个筛选'), false);
    });

    test('多重相同文字元素录制（点击第1个）：默认完全匹配并智能补全 多个筛选: 1', () {
      final payload = json.encode({
        'text': '删除',
        'index': 1,
        'total': 3,
      });

      scriptProvider.handleScriptMessage('点击文字|$payload');

      expect(testTab.scripts.length, 1);
      final script = testTab.scripts[0];
      expect(script.type, '点击文字');
      expect(script.params['点击文本'], '删除');
      expect(script.params['完全匹配'], true);
      expect(script.params['多个筛选'], 1);
    });

    test('多重相同文字元素录制（点击第2个）：默认完全匹配并智能补全 多个筛选: 2', () {
      final payload = json.encode({
        'text': '删除',
        'index': 2,
        'total': 3,
      });

      scriptProvider.handleScriptMessage('点击文字|$payload');

      expect(testTab.scripts.length, 1);
      final script = testTab.scripts[0];
      expect(script.type, '点击文字');
      expect(script.params['点击文本'], '删除');
      expect(script.params['完全匹配'], true);
      expect(script.params['多个筛选'], 2);
    });

    test('兼容性解析：传统竖线分隔消息亦默认开启完全匹配与筛选', () {
      scriptProvider.handleScriptMessage('点击文字|查看详情|3');

      expect(testTab.scripts.length, 1);
      final script = testTab.scripts[0];
      expect(script.type, '点击文字');
      expect(script.params['点击文本'], '查看详情');
      expect(script.params['完全匹配'], true);
      expect(script.params['多个筛选'], 3);
    });

    test('负数筛选（如 -1 倒数第1个）：能正常识别并保存', () {
      scriptProvider.handleScriptMessage('点击文字|末尾按钮|-1');

      expect(testTab.scripts.length, 1);
      final script = testTab.scripts[0];
      expect(script.type, '点击文字');
      expect(script.params['点击文本'], '末尾按钮');
      expect(script.params['完全匹配'], true);
      expect(script.params['多个筛选'], -1);
    });

    test('悬浮通知文本流验证', () async {
      final emittedActions = <String>[];
      final subscription = scriptProvider.lastRecordedActionStream.listen(
        emittedActions.add,
      );

      // 单个元素
      scriptProvider.handleScriptMessage(
        '点击文字|${json.encode({'text': '确定', 'index': 1, 'total': 1})}',
      );

      // 多个元素中的第2个
      scriptProvider.handleScriptMessage(
        '点击文字|${json.encode({'text': '编辑', 'index': 2, 'total': 4})}',
      );

      await Future.delayed(const Duration(milliseconds: 50));

      expect(emittedActions, [
        '点击文字: 确定',
        '点击文字: 编辑 (第2个/共4个)',
      ]);

      await subscription.cancel();
    });

    test('白鹭引擎 Canvas 游戏虚拟节点录制：JS源码包含舞台碰撞探测与坐标反算', () {
      expect(ScriptProvider.recordingJs.contains('tryRecordEgretCanvas'), true);
      expect(ScriptProvider.recordingJs.contains('findEgretStage'), true);
      expect(ScriptProvider.recordingJs.contains('pointerup'), true);
      expect(ScriptProvider.recordingJs.contains('touchend'), true);
      expect(ScriptProvider.recordingJs.contains('touchstart'), true);
      expect(ScriptProvider.recordingJs.contains('extractCanvasFromEvent'), true);
      expect(ScriptProvider.recordingJs.contains('stageW'), true);
      expect(ScriptProvider.recordingJs.contains('localToGlobal'), true);

      // 模拟接收从 Canvas 游戏录制派发的点击文字消息
      final payload = json.encode({
        'text': '商城',
        'index': 1,
        'total': 1,
      });

      scriptProvider.handleScriptMessage('点击文字|$payload');

      expect(testTab.scripts.length, 1);
      final script = testTab.scripts[0];
      expect(script.type, '点击文字');
      expect(script.params['点击文本'], '商城');
      expect(script.params['完全匹配'], true);
    });

    test('点击表单提交按钮去重保护：同名的点击文字自动合并为输入框提交', () {
      // 模拟自定义按钮先触发点击文字，紧接着触发表单提交
      scriptProvider.handleScriptMessage(
        '点击文字|${json.encode({'text': '提交表单', 'index': 1, 'total': 1})}',
      );
      scriptProvider.handleScriptMessage(
        '点击提交按钮|${json.encode({
          '按钮文本': '提交表单',
          '表单数据': {'用户名': 'auok_user'},
        })}',
      );

      // 验证自动去重，仅保留 1 条“输入框提交”脚本
      expect(testTab.scripts.length, 1);
      expect(testTab.scripts[0].type, '输入框提交');
      expect(testTab.scripts[0].params['提交按钮文字'], '提交表单');
    });

    test('防吞脚本保护：切换侧边栏调用 cancelLastRecordingIfRecent 不得删除已有或刚录制的脚本', () {
      scriptProvider.stopRecording();
      scriptProvider.addScript(Script(type: '点击文字', params: {'点击文本': '手动步骤'}));
      scriptProvider.cancelLastRecordingIfRecent();
      expect(testTab.scripts.length, 1);

      scriptProvider.startRecording();
      scriptProvider.handleScriptMessage(
        '点击文字|${json.encode({'text': '刚录制的按钮', 'index': 1, 'total': 1})}',
      );
      scriptProvider.cancelLastRecordingIfRecent();
      expect(testTab.scripts.length, 2);
      expect(testTab.scripts.last.params['点击文本'], '刚录制的按钮');
    });

    test('已有同名“点击文字”脚本时开始录制并提交表单，不得误删原有脚本', () async {
      scriptProvider.stopRecording();
      scriptProvider.addScript(Script(type: '点击文字', params: {'点击文本': '提交'}));
      // 模拟用户先已存在脚本列表，间隔后开始录制
      scriptProvider.startRecording();
      await Future.delayed(const Duration(milliseconds: 1250));
      scriptProvider.handleScriptMessage(
        '点击提交按钮|${json.encode({
          '按钮文本': '提交',
          '表单数据': {'key': 'val'},
        })}',
      );

      expect(testTab.scripts.length, 2);
      expect(testTab.scripts[0].type, '点击文字');
      expect(testTab.scripts[1].type, '输入框提交');
    });

    testWidgets('BottomGridMenu 在录制中自动切换显示“停止录制”', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BottomGridMenu(
              onBookmarksHistory: () {},
              onAutoRefresh: () {},
              onRecordScript: () {},
              onCookieManager: () {},
              onDownloads: () {},
              onSettings: () {},
              isRecording: true,
            ),
          ),
        ),
      );

      expect(find.text('停止录制'), findsOneWidget);
      expect(find.text('录制脚本'), findsNothing);
    });
  });
}
