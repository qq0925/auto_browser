import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';
import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'dart:math';
import '../models/script.dart';
import '../providers/browser_provider.dart';
import '../providers/script_provider.dart';
import 'cookie_service.dart';

class _StepExecutionResult {
  final bool success;
  final bool isNavTrigger;
  final bool isSkipped;
  final String? message;
  final String? navMark;
  final String? preUrl;
  const _StepExecutionResult({
    required this.success,
    this.isNavTrigger = false,
    this.isSkipped = false,
    this.message,
    this.navMark,
    this.preUrl,
  });
}

class ScriptExecutor {
  /// 单步轮询默认超时时间（默认 5 秒，支持单测覆写加速失败路径验证）
  final Duration defaultStepTimeout;

  ScriptExecutor({this.defaultStepTimeout = const Duration(seconds: 5)});

  /// 可中断分段等待：支持停止时 100ms 内快速退出长延时
  Future<bool> _delayInterruptible(
    int totalMs, {
    bool Function()? isCancelled,
  }) async {
    if (totalMs <= 0) return !(isCancelled?.call() ?? false);
    if (isCancelled == null) {
      await Future.delayed(Duration(milliseconds: totalMs));
      return true;
    }
    final stopwatch = Stopwatch()..start();
    while (stopwatch.elapsedMilliseconds < totalMs) {
      if (isCancelled()) return false;
      final remain = totalMs - stopwatch.elapsedMilliseconds;
      await Future.delayed(Duration(milliseconds: min(100, remain)));
    }
    return !isCancelled();
  }

  // Execute a script on the given controller
  Future<bool> execute(InAppWebViewController? controller, Script script,
      {int executionDelay = 1000,
      bool fastMode = false,
      Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged,
      Future<void> Function({
        String? preNavToken,
        String? preUrl,
        int? preLoadStartEpoch,
        int? preLoadStopEpoch,
        int probeWindowMs,
      })? waitForPageLoad,
      ({bool isLoading, int startEpoch, int stopEpoch}) Function()?
          getTabLoadState,
      bool Function()? isEgretGameTab,
      VoidCallback? onEgretDetected,
      void Function(bool didExecuteAction)? onActionExecuted,
      bool Function()? isCancelled,
      List<Script>? scripts,
      Map<String, String>? variables}) async {
    if (!script.isEnabled) return false;
    if (isCancelled?.call() ?? false) return false;

    // 动态解析脚本参数中的变量 (${varName})
    final resolvedScript = _resolveVariables(script, variables);

    // 仅在可能读取 JS 全局变量表的脚本类型（自定义JS）下注入 window._auokVars，降低极速循环 IPC 开销
    if (controller != null &&
        variables != null &&
        variables.isNotEmpty &&
        (resolvedScript.type == '自定义JS' ||
            (resolvedScript.params['js内容']?.toString().isNotEmpty ?? false))) {
      try {
        final varsJson = jsonEncode(variables);
        await controller.evaluateJavascript(
            source: 'try { window._auokVars = $varsJson; } catch(e) {}');
      } catch (_) {}
    }

    final repeatCount = resolvedScript.params['重复次数'] ?? 1;
    bool success = true;
    bool lastStepSkipped = false;
    bool triggeredFlowControl = false;
    String? lastStepMessage;

    for (var i = 0; i < repeatCount; i++) {
      if (isCancelled?.call() ?? false) return false;
      lastStepSkipped = false;
      triggeredFlowControl = false;
      lastStepMessage = null;

      // 1. 识别原生导航类动作（进入网址、刷新网页、网页后退、网页前进）
      final isNavAction = resolvedScript.type == '进入网址' ||
          resolvedScript.type == '刷新网页' ||
          resolvedScript.type == '网页后退' ||
          resolvedScript.type == '网页前进';

      // 2. 步骤前智能等待：极速模式下仅在显式勾选【等待网页加载】时等待；稳定模式下加载中也会等待就绪
      if (waitForPageLoad != null) {
        bool needsWaitBefore = resolvedScript.params['等待网页加载'] == true;
        if (!fastMode) {
          if (!needsWaitBefore && getTabLoadState != null) {
            needsWaitBefore = getTabLoadState().isLoading;
          } else if (!needsWaitBefore && controller != null) {
            try {
              needsWaitBefore = await controller.isLoading();
            } catch (_) {}
          }
        }
        if (needsWaitBefore) {
          onStatusChanged?.call(ScriptStatus.waiting, '等待网页加载完成...', null);
          await waitForPageLoad();
        }
      }

      // 3. 单步显式配置的执行延迟（仅在明确设置【执行延迟】时在执行前等待；全局延迟留待真正命中操作后再节流）
      final hasExplicitStepDelay = script.params.containsKey('执行延迟');
      final int explicitStepDelay =
          hasExplicitStepDelay ? (script.params['执行延迟'] as int? ?? 0) : 0;

      if (hasExplicitStepDelay && explicitStepDelay > 0) {
        onStatusChanged?.call(
            ScriptStatus.waiting, '等待延迟 ${explicitStepDelay}ms...', 0.0);
        final ok = await _delayInterruptible(explicitStepDelay,
            isCancelled: isCancelled);
        if (!ok) return false;
        onStatusChanged?.call(
            ScriptStatus.waiting, '等待延迟 ${explicitStepDelay}ms...', 1.0);
      }

      onStatusChanged?.call(ScriptStatus.running, null, null);

      bool result = false;
      bool lastStepTriggeredNav = false;

      // 仅对原生导航指令与表单提交提前采集 preUrl / 注入 navMark，点击类指令改由 JS 命中时零开销顺带写入
      String? preUrl;
      String? navToken;
      final preLoadState = getTabLoadState?.call();
      if (controller != null &&
          (isNavAction || resolvedScript.type == '输入框提交')) {
        try {
          preUrl = (await controller.getUrl())?.toString();
          navToken = 'nav_${DateTime.now().microsecondsSinceEpoch}';
          await controller.evaluateJavascript(
            source: 'window.__auok_nav_mark = "$navToken";',
          );
        } catch (_) {}
      }

      if (repeatCount > 1) {
        onStatusChanged?.call(
            ScriptStatus.running, '正在执行第 ${i + 1}/$repeatCount 次', null);
      }

      // 执行前置脚本
      if (resolvedScript.params['执行每个脚本前执行'] != null) {
        final beforeScriptMap = resolvedScript.params['执行每个脚本前执行'];
        if (beforeScriptMap is Map) {
          final beforeScript =
              Script.fromUserMap(Map<String, dynamic>.from(beforeScriptMap));
          await execute(controller, beforeScript,
              executionDelay: executionDelay,
              fastMode: fastMode,
              waitForPageLoad: waitForPageLoad,
              getTabLoadState: getTabLoadState,
              isEgretGameTab: isEgretGameTab,
              onEgretDetected: onEgretDetected,
              variables: variables,
              onStatusChanged: (status, msg, prog) {
            if (status == ScriptStatus.running ||
                status == ScriptStatus.waiting) {
              onStatusChanged?.call(status, '前置: ${msg ?? "正在执行..."}', prog);
            } else if (status == ScriptStatus.failure) {
              debugPrint('Before script failed: $msg');
            }
          });
        }
      }

      // 脚本安全执行超时保护（固定 30 秒，防止单步 JS 卡死）
      const Duration timeoutDuration = Duration(seconds: 30);
      const String timeoutDesc = '30 秒';
      void emitStepStatus(
          ScriptStatus status, String? message, double? progress) {
        if (status == ScriptStatus.jump ||
            status == ScriptStatus.replaced ||
            status == ScriptStatus.callSubroutine ||
            status == ScriptStatus.stopped ||
            status == ScriptStatus.paused) {
          triggeredFlowControl = true;
        }
        onStatusChanged?.call(status, message, progress);
      }

      try {
        final stepResult = await _executeSingleStep(
          controller,
          resolvedScript,
          emitStepStatus,
          scripts,
          variables: variables,
          originalScript: script,
          executionDelay: executionDelay,
          fastMode: fastMode,
          waitForPageLoad: waitForPageLoad,
          getTabLoadState: getTabLoadState,
          isEgretGameTab: isEgretGameTab,
          onEgretDetected: onEgretDetected,
          onActionExecuted: onActionExecuted,
          isCancelled: isCancelled,
        ).timeout(timeoutDuration + const Duration(milliseconds: 200));
        result = stepResult.success;
        lastStepTriggeredNav = stepResult.isNavTrigger;
        if (stepResult.navMark != null) navToken = stepResult.navMark;
        if (stepResult.preUrl != null) preUrl = stepResult.preUrl;
        if (stepResult.isSkipped) {
          lastStepSkipped = true;
        }
        if (stepResult.message != null) {
          lastStepMessage = stepResult.message;
        }
        onActionExecuted?.call(!stepResult.isSkipped);
      } on TimeoutException {
        final skipWhenNotFound =
            resolvedScript.params['未找到时跳过'] as bool? ?? true;
        if (skipWhenNotFound &&
            (resolvedScript.type == '点击文字' ||
                resolvedScript.type == '点击图片')) {
          final rawTarget = (resolvedScript.params['点击文本'] ??
                  resolvedScript.params['图片地址'] ??
                  '')
              .toString();
          final target =
              rawTarget.trim().isEmpty && resolvedScript.type == '点击文字'
                  ? '任意链接'
                  : rawTarget;
          final msg = '超时未找到目标 [$target]，已跳过';
          result = true;
          lastStepSkipped = true;
          lastStepMessage = msg;
          onActionExecuted?.call(false);
        } else {
          onStatusChanged?.call(
              ScriptStatus.failure, '脚本执行超时 ($timeoutDesc)', null);
          result = false;
          lastStepTriggeredNav = false;
        }
      } catch (e) {
        onStatusChanged?.call(ScriptStatus.failure, '脚本执行异常: $e', null);
        result = false;
        lastStepTriggeredNav = false;
      }

      // 4. 关键：导航与跨页动作事件驱动等待！
      // 稳定模式等待整页 onLoadStop + DOM 就绪；极速模式由 waitForPageLoad 内部跳过整页资源等待，仅等到 HTML DOM 解析出现节点即刻放行（防止网络未回包前查空报“未找到目标”）。
      final needWaitAfter = !lastStepSkipped &&
          (isNavAction ||
              lastStepTriggeredNav ||
              resolvedScript.params['等待网页加载'] == true ||
              resolvedScript.type == '输入框提交');

      if (result && needWaitAfter && waitForPageLoad != null) {
        onStatusChanged?.call(ScriptStatus.waiting, '等待新网页加载完成...', null);
        await waitForPageLoad(
          preNavToken: navToken,
          preUrl: preUrl,
          preLoadStartEpoch: preLoadState?.startEpoch,
          preLoadStopEpoch: preLoadState?.stopEpoch,
          probeWindowMs: isNavAction
              ? 800
              : ((lastStepTriggeredNav || resolvedScript.type == '输入框提交')
                  ? 350
                  : 80),
        );
      }

      // 执行后置脚本
      if (resolvedScript.params['执行每个脚本后执行'] != null) {
        final afterScriptMap = resolvedScript.params['执行每个脚本后执行'];
        if (afterScriptMap is Map) {
          final afterScript =
              Script.fromUserMap(Map<String, dynamic>.from(afterScriptMap));
          await execute(controller, afterScript,
              executionDelay: executionDelay,
              fastMode: fastMode,
              waitForPageLoad: waitForPageLoad,
              getTabLoadState: getTabLoadState,
              isEgretGameTab: isEgretGameTab,
              onEgretDetected: onEgretDetected,
              variables: variables,
              onStatusChanged: (status, msg, prog) {
            if (status == ScriptStatus.running ||
                status == ScriptStatus.waiting) {
              onStatusChanged?.call(status, '后置: ${msg ?? "正在执行..."}', prog);
            } else if (status == ScriptStatus.failure) {
              debugPrint('After script failed: $msg');
            }
          });
        }
      }

      if (!result) {
        success = false;
        onStatusChanged?.call(ScriptStatus.failure, '执行失败', null);
        break;
      }

      const instantControlTypes = {
        "跳转脚本",
        "脚本替换",
        "执行本地脚本集",
        "脚本停止",
        "脚本暂停",
        "控制脚本开关",
      };

      // 5. 全局延迟节流：仅对真正命中执行的交互步骤生效；未找到目标直接跳过及流程控制指令 0ms 放行
      if (!lastStepSkipped &&
          !hasExplicitStepDelay &&
          !instantControlTypes.contains(resolvedScript.type)) {
        if (executionDelay > 0) {
          onStatusChanged?.call(
              ScriptStatus.waiting, '等待延迟 ${executionDelay}ms...', 0.0);
          final ok = await _delayInterruptible(executionDelay,
              isCancelled: isCancelled);
          if (!ok) return false;
          onStatusChanged?.call(
              ScriptStatus.waiting, '等待延迟 ${executionDelay}ms...', 1.0);
        } else if (!needWaitAfter &&
            (resolvedScript.type == '点击文字' ||
                resolvedScript.type == '点击图片')) {
          // 0ms 极速模式下仅让出事件循环微任务，不阻塞 16ms
          await Future.delayed(Duration.zero);
        }
      }
    }

    const flowControlTypes = {
      "跳转脚本",
      "脚本替换",
      "执行本地脚本集",
      "脚本停止",
      "脚本暂停",
    };
    if (success &&
        !triggeredFlowControl &&
        !flowControlTypes.contains(resolvedScript.type)) {
      onStatusChanged?.call(
        lastStepSkipped ? ScriptStatus.skipped : ScriptStatus.success,
        lastStepMessage,
        1.0,
      );
    }

    return success;
  }

  Future<_StepExecutionResult> _executeSingleStep(
    InAppWebViewController? controller,
    Script script,
    Function(ScriptStatus status, String? message, double? progress)?
        onStatusChanged,
    List<Script>? scripts, {
    Map<String, String>? variables,
    Script? originalScript,
    int executionDelay = 1000,
    bool fastMode = false,
    Future<void> Function({
      String? preNavToken,
      String? preUrl,
      int? preLoadStartEpoch,
      int? preLoadStopEpoch,
      int probeWindowMs,
    })? waitForPageLoad,
    ({bool isLoading, int startEpoch, int stopEpoch}) Function()?
        getTabLoadState,
    bool Function()? isEgretGameTab,
    VoidCallback? onEgretDetected,
    void Function(bool didExecuteAction)? onActionExecuted,
    bool Function()? isCancelled,
  }) async {
    const nonControllerTypes = {
      "控制脚本开关",
      "跳转脚本",
      "延时脚本",
      "脚本停止",
      "脚本暂停",
      "脚本替换",
      "执行本地脚本集",
      "通知栏提醒",
      "新建窗口并执行脚本",
      "逻辑脚本-时间对比",
    };
    if (controller == null && !nonControllerTypes.contains(script.type)) {
      onStatusChanged?.call(ScriptStatus.failure, 'WebView 控制器未就绪', null);
      return const _StepExecutionResult(success: false);
    }

    switch (script.type) {
      case "点击文字":
        return await _executeClickScript(controller!, script,
            onStatusChanged: onStatusChanged,
            onEgretDetected: onEgretDetected,
            isCancelled: isCancelled);
      case "输入框提交":
        final ok = await _executeFormSubmit(controller!, script,
            isCancelled: isCancelled);
        return _StepExecutionResult(success: ok, isNavTrigger: ok);
      case "间隔时间":
        final ok = await _executeIntervalScript(
            controller!, script, onStatusChanged,
            isCancelled: isCancelled);
        return _StepExecutionResult(success: ok);
      case "自定义JS":
        final ok = await _executeCustomJs(controller!, script,
            isEgretGameTab: isEgretGameTab,
            onStatusChanged: onStatusChanged,
            isCancelled: isCancelled);
        return _StepExecutionResult(success: ok);
      case "进入网址":
        final ok = await _executeNavigate(controller!, script);
        return _StepExecutionResult(success: ok, isNavTrigger: ok);
      case "点击图片":
        return await _executeClickImage(controller!, script,
            onStatusChanged: onStatusChanged,
            isCancelled: isCancelled);
      case "刷新网页":
        await controller!.reload();
        return const _StepExecutionResult(success: true, isNavTrigger: true);
      case "网页后退":
        final canBack = await controller!.canGoBack();
        if (canBack) await controller.goBack();
        return const _StepExecutionResult(success: true, isNavTrigger: true);
      case "网页前进":
        final canForward = await controller!.canGoForward();
        if (canForward) await controller.goForward();
        return const _StepExecutionResult(success: true, isNavTrigger: true);
      case "脚本停止":
        onStatusChanged?.call(ScriptStatus.stopped, '脚本已停止', null);
        return const _StepExecutionResult(success: true);
      case "脚本暂停":
        onStatusChanged?.call(ScriptStatus.paused, '脚本已暂停', null);
        return const _StepExecutionResult(success: true);
      case "脚本替换":
        if (script.targetScriptPath != null) {
          onStatusChanged?.call(
              ScriptStatus.replaced, script.targetScriptPath, null);
          return const _StepExecutionResult(success: true);
        } else {
          onStatusChanged?.call(ScriptStatus.failure, '未指定替换脚本集', null);
          return const _StepExecutionResult(success: false);
        }
      case "执行本地脚本集":
        if (script.targetScriptPath != null) {
          onStatusChanged?.call(
              ScriptStatus.callSubroutine, script.targetScriptPath, null);
          return const _StepExecutionResult(success: true);
        } else {
          onStatusChanged?.call(ScriptStatus.failure, '未指定脚本集', null);
          return const _StepExecutionResult(success: false);
        }
      case "通知栏提醒":
        if (script.params['提醒内容'] != null) {
          onStatusChanged?.call(
              ScriptStatus.notification, script.params['提醒内容'], null);
          return const _StepExecutionResult(success: true);
        } else {
          onStatusChanged?.call(ScriptStatus.failure, '未指定提醒内容', null);
          return const _StepExecutionResult(success: false);
        }
      case "延时脚本":
        return const _StepExecutionResult(success: true);

      case "控制脚本开关":
        if (scripts != null) {
          final indicesStr = script.params['脚本序号']?.toString();
          final action = script.params['开关动作']?.toString();

          if (indicesStr != null && action != null) {
            final indices = indicesStr
                .split(RegExp(r'[\s,，;；]+'))
                .map((e) => int.tryParse(e))
                .where((e) => e != null)
                .cast<int>()
                .toList();

            for (var index in indices) {
              final listIndex = index - 1;
              if (listIndex >= 0 && listIndex < scripts.length) {
                final targetScript = scripts[listIndex];
                switch (action) {
                  case '禁用':
                    targetScript.isEnabled = false;
                    break;
                  case '启用':
                    targetScript.isEnabled = true;
                    break;
                  case '反相':
                    targetScript.isEnabled = !targetScript.isEnabled;
                    break;
                }
              }
            }
            onStatusChanged?.call(ScriptStatus.success,
                '已更新脚本状态: $indicesStr -> $action', null);
            return const _StepExecutionResult(success: true);
          }
        }
        onStatusChanged?.call(ScriptStatus.failure, '控制脚本开关参数错误', null);
        return const _StepExecutionResult(success: false);

      case "逻辑脚本-出现文字":
        final ok = await _executeLogicScriptAppearText(
          controller!,
          script,
          onStatusChanged,
          executionDelay: executionDelay,
          fastMode: fastMode,
          waitForPageLoad: waitForPageLoad,
          getTabLoadState: getTabLoadState,
          isEgretGameTab: isEgretGameTab,
          onEgretDetected: onEgretDetected,
          onActionExecuted: onActionExecuted,
          scripts: scripts,
          variables: variables,
        );
        return _StepExecutionResult(success: ok);

      case "逻辑脚本-时间对比":
        final ok = await _executeLogicScriptTimeComparison(
          controller,
          script,
          onStatusChanged,
          cacheOwner: originalScript ?? script,
          executionDelay: executionDelay,
          fastMode: fastMode,
          waitForPageLoad: waitForPageLoad,
          getTabLoadState: getTabLoadState,
          isEgretGameTab: isEgretGameTab,
          onEgretDetected: onEgretDetected,
          onActionExecuted: onActionExecuted,
          scripts: scripts,
          variables: variables,
        );
        return _StepExecutionResult(success: ok);

      case "逻辑脚本-数值对比":
        final ok = await _executeLogicScriptValueComparison(
          controller!,
          script,
          onStatusChanged,
          executionDelay: executionDelay,
          fastMode: fastMode,
          waitForPageLoad: waitForPageLoad,
          getTabLoadState: getTabLoadState,
          isEgretGameTab: isEgretGameTab,
          onEgretDetected: onEgretDetected,
          onActionExecuted: onActionExecuted,
          scripts: scripts,
          variables: variables,
        );
        return _StepExecutionResult(success: ok);

      case "新建窗口并执行脚本":
        final ok = await _executeNewWindowScript(script, onStatusChanged);
        return _StepExecutionResult(success: ok);

      case "跳转脚本":
        final ok = await _executeJumpScript(script, onStatusChanged);
        return _StepExecutionResult(success: ok);

      case "滑动页面":
        final ok = await _executeScrollPage(controller!, script, onStatusChanged,
            isEgretGameTab: isEgretGameTab);
        return _StepExecutionResult(success: ok);

      case "等待文字出现":
        final ok = await _executeWaitForText(
            controller!, script, onStatusChanged,
            isEgretGameTab: isEgretGameTab,
            isCancelled: isCancelled);
        return _StepExecutionResult(success: ok);

      case "提取文字":
        final ok = await _executeExtractText(controller!, script, onStatusChanged,
            variables: variables,
            isCancelled: isCancelled);
        return _StepExecutionResult(success: ok);

      case "设置Cookie":
        final ok = await _executeSetCookie(controller!, script, onStatusChanged);
        return _StepExecutionResult(success: ok);

      case "清除Cookie":
        final ok = await _executeClearCookie(controller!, script, onStatusChanged);
        return _StepExecutionResult(success: ok);

      case "变量计算":
        final ok = _executeVariableOperation(
          script,
          onStatusChanged,
          variables: variables,
        );
        return _StepExecutionResult(success: ok);

      default:
        return const _StepExecutionResult(success: true);
    }
  }

  Future<bool> _executeSetCookie(
    InAppWebViewController controller,
    Script script,
    Function(ScriptStatus status, String? message, double? progress)?
        onStatusChanged,
  ) async {
    try {
      final url = await controller.getUrl();
      final urlString = url?.toString() ?? '';
      if (urlString.isEmpty) {
        onStatusChanged?.call(ScriptStatus.failure, '无法获取当前页面网址', null);
        return false;
      }

      final profileName = script.params['账号存档名称'] as String?;
      final cookieName = script.params['Cookie名称'] as String?;
      final cookieValue = script.params['Cookie值'] as String?;
      final autoReload = script.params['设置后刷新页面'] as bool? ?? true;

      if (profileName != null && profileName.isNotEmpty) {
        // 通过账号存档切换
        final success = await CookieService.applyProfile(
          profileName: profileName,
          urlString: urlString,
        );
        if (!success) {
          onStatusChanged?.call(
              ScriptStatus.failure, '未找到或无法应用账号存档: $profileName', null);
          return false;
        }
        onStatusChanged?.call(
            ScriptStatus.success, '已应用账号存档: $profileName', null);
      } else if (cookieName != null && cookieName.isNotEmpty) {
        // 设置单个 Cookie
        await CookieService.setCookie(
          urlString: urlString,
          name: cookieName,
          value: cookieValue ?? '',
        );
        onStatusChanged?.call(
            ScriptStatus.success, '已设置 Cookie: $cookieName', null);
      } else {
        onStatusChanged?.call(
            ScriptStatus.failure, '未指定账号存档名称或 Cookie 名称', null);
        return false;
      }

      if (autoReload) {
        await controller.reload();
      }
      return true;
    } catch (e) {
      onStatusChanged?.call(ScriptStatus.failure, '设置 Cookie 异常: $e', null);
      return false;
    }
  }

  Future<bool> _executeClearCookie(
    InAppWebViewController controller,
    Script script,
    Function(ScriptStatus status, String? message, double? progress)?
        onStatusChanged,
  ) async {
    try {
      final isClearAll = script.params['清除全部站点'] as bool? ?? false;
      final autoReload = script.params['清除后刷新页面'] as bool? ?? true;

      if (isClearAll) {
        await CookieService.clearAllCookies();
        onStatusChanged?.call(ScriptStatus.success, '已清除全部站点 Cookie', null);
      } else {
        final url = await controller.getUrl();
        final urlString = url?.toString() ?? '';
        if (urlString.isNotEmpty) {
          await CookieService.clearCookiesForUrl(urlString);
          onStatusChanged?.call(
              ScriptStatus.success, '已清除当前站点 Cookie', null);
        }
      }

      if (autoReload) {
        await controller.reload();
      }
      return true;
    } catch (e) {
      onStatusChanged?.call(ScriptStatus.failure, '清除 Cookie 异常: $e', null);
      return false;
    }
  }

  Future<bool> _executeIntervalScript(
      InAppWebViewController controller,
      Script script,
      Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged,
      {bool Function()? isCancelled}) async {
    final params = script.params;
    final h = params['时间间隔-小时'] ?? 0;
    final m = params['时间间隔-分钟'] ?? 0;
    final s = params['时间间隔-秒'] ?? 0;

    int totalSeconds = h * 3600 + m * 60 + s;
    if (totalSeconds <= 0) return true;

    for (var i = totalSeconds; i > 0; i--) {
      if (isCancelled?.call() ?? false) return false;
      double progress = 1.0 - (i / totalSeconds);
      onStatusChanged?.call(ScriptStatus.waiting, '等待延迟 ${i}s', progress);
      final ok = await _delayInterruptible(1000, isCancelled: isCancelled);
      if (!ok) return false;
    }
    onStatusChanged?.call(ScriptStatus.waiting, '等待延迟 0s', 1.0);

    if (params['间隔时间后执行脚本'] != null) {
      final scriptPath = params['间隔时间后执行脚本'] as String;
      if (scriptPath.isNotEmpty) {
        onStatusChanged?.call(ScriptStatus.callSubroutine, scriptPath, null);
      }
    }

    return true;
  }

  /// 返回动作级内置默认超时时间（默认 5000 毫秒）
  Duration _getStepTimeout(Script script, {int defaultMs = 5000}) {
    if (defaultStepTimeout != const Duration(seconds: 5)) {
      return defaultStepTimeout;
    }
    return Duration(milliseconds: defaultMs);
  }

  /// 解析点击目标未找到时的轮询等待时间：
  /// - 开启【未找到时跳过】（默认开启）时使用 0ms 即时探测直接跳过；
  /// - 关闭【未找到时跳过】时使用内置 5 秒轮询等待直至目标出现或超时失败。
  Duration _getElementWaitTimeout(Script script) {
    final skipWhenNotFound = script.params['未找到时跳过'] as bool? ?? true;
    if (skipWhenNotFound) {
      return Duration.zero;
    }
    return _getStepTimeout(script);
  }

  /// 智能自适应微轮询（Action Auto-Wait）：
  /// - 前 3 次使用极速 25ms 间隔探测（已就绪元素 0ms 瞬间命中，极速无感响应）；
  /// - 4~10 次使用 50ms 平滑探测；
  /// - 随后按 100ms 平稳微轮询，兼顾极速响应与现代框架（Vue/React）异步渲染容错。
  Future<bool> _pollUntilSuccess(
    Future<bool> Function() action, {
    Duration timeout = const Duration(milliseconds: 5000),
    bool Function()? isCancelled,
  }) async {
    final stopwatch = Stopwatch()..start();
    int attempts = 0;
    while (true) {
      if (isCancelled?.call() ?? false) return false;
      try {
        final success = await action();
        if (success) return true;
      } catch (_) {}
      if (isCancelled?.call() ?? false) return false;
      final remainingMs =
          timeout.inMilliseconds - stopwatch.elapsedMilliseconds;
      if (remainingMs <= 0) break;
      final stepDelay = attempts < 3 ? 25 : (attempts < 10 ? 50 : 100);
      await Future.delayed(
          Duration(milliseconds: min(stepDelay, remainingMs)));
      attempts++;
    }
    return false;
  }

  /// 通用 DOM 可见性过滤、位置约束、Canvas 环境检测与全仿真交互事件链 JS 工具函数
  static const String _highlightJs = '''
    function _auokHasCanvasGameCandidate() {
      try {
        if (typeof window !== 'undefined' && (window.egret || window.player)) return true;
        if (document.querySelector('canvas, .egret-player')) return true;
        const iframes = document.getElementsByTagName('iframe');
        for (let i = 0; i < iframes.length; i++) {
          try {
            const iwin = iframes[i].contentWindow;
            const idoc = iframes[i].contentDocument || (iwin && iwin.document);
            if ((iwin && (iwin.egret || iwin.player)) || (idoc && idoc.querySelector('canvas, .egret-player'))) {
              return true;
            }
          } catch (_) {}
        }
      } catch (_) {}
      return false;
    }

    // 元素可见性判定：过滤 display:none、visibility:hidden、hidden 属性或零尺寸的隐藏节点
    function _auokIsVisible(el) {
      if (!el) return false;
      try {
        if (el.hidden === true || (el.getAttribute && el.getAttribute('hidden') !== null)) return false;
        if (el.getAttribute && el.getAttribute('aria-hidden') === 'true') return false;
        if (el.style && (el.style.display === 'none' || el.style.visibility === 'hidden')) return false;
        if (typeof window !== 'undefined' && typeof window.getComputedStyle === 'function') {
          const st = window.getComputedStyle(el);
          if (st && (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0')) return false;
        }
        if (typeof el.offsetWidth === 'number' && typeof el.offsetHeight === 'number') {
          if (el.offsetWidth === 0 && el.offsetHeight === 0) {
            if (typeof el.getClientRects === 'function' && el.getClientRects().length === 0) return false;
            if (typeof el.getClientRects !== 'function') return false;
          }
        }
      } catch(_) {}
      return true;
    }

    // 精确定位候选元素在网页中的真实位置并校验【在此之后】与【在此之前】约束（支持多个相同 outerHTML 按钮区分）
    function _auokFilterByPosition(elements, afterText, beforeText) {
      const afterClean = (afterText || '').trim();
      const beforeClean = (beforeText || '').trim();
      if (!afterClean && !beforeClean) return elements;
      if (!elements || elements.length === 0) return [];

      const htmlCountMap = {};
      return elements.filter(function(link) {
        if (!link) return false;

        // 通道 A：基于 DOM compareDocumentPosition 与最深层文本叶子节点比对
        if (typeof link.compareDocumentPosition === 'function' && typeof document !== 'undefined' && document.querySelectorAll) {
          try {
            const allNodes = Array.from(document.querySelectorAll('*')).filter(function(n) {
              const t = (n.tagName || '').toLowerCase();
              return !['html', 'head', 'style', 'script', 'meta', 'link', 'noscript', 'title', 'body'].includes(t);
            });
            if (afterClean) {
              const afterMatches = allNodes.filter(function(n) {
                return n !== link && !link.contains(n) && (n.innerText || n.textContent || '').includes(afterClean);
              });
              const afterLeaves = afterMatches.filter(function(n) {
                return !afterMatches.some(function(o) { return o !== n && n.contains && n.contains(o); });
              });
              if (afterLeaves.length > 0) {
                const isAfterAny = afterLeaves.some(function(afterNode) {
                  return Boolean(link.compareDocumentPosition(afterNode) & 2);
                });
                if (!isAfterAny) return false;
              }
            }
            if (beforeClean) {
              const beforeMatches = allNodes.filter(function(n) {
                return n !== link && !link.contains(n) && (n.innerText || n.textContent || '').includes(beforeClean);
              });
              const beforeLeaves = beforeMatches.filter(function(n) {
                return !beforeMatches.some(function(o) { return o !== n && n.contains && n.contains(o); });
              });
              if (beforeLeaves.length > 0) {
                const isBeforeAny = beforeLeaves.some(function(beforeNode) {
                  return Boolean(link.compareDocumentPosition(beforeNode) & 4);
                });
                if (!isBeforeAny) return false;
              }
            }
          } catch(_) {}
        }

        // 通道 B：基于唯一临时标记或相同 outerHTML 出现次序的字符流偏移校验
        if (typeof document !== 'undefined' && document.body && typeof document.body.innerHTML === 'string') {
          const linkHTML = link.outerHTML || '';
          const seenCount = htmlCountMap[linkHTML] || 0;
          htmlCountMap[linkHTML] = seenCount + 1;

          let linkPosition = -1;
          let bodyHTML = document.body.innerHTML;
          try {
            if (typeof link.setAttribute === 'function' && typeof link.removeAttribute === 'function') {
              link.setAttribute('data-auok-pos', '1');
              const markedHTML = document.body.innerHTML;
              const markerIdx = markedHTML.indexOf('data-auok-pos="1"');
              link.removeAttribute('data-auok-pos');
              if (markerIdx !== -1) {
                linkPosition = markerIdx;
              }
            }
          } catch(_) {}

          if (linkPosition === -1 && linkHTML) {
            let fromIdx = 0;
            for (let k = 0; k <= seenCount; k++) {
              linkPosition = bodyHTML.indexOf(linkHTML, fromIdx);
              if (linkPosition === -1) break;
              fromIdx = linkPosition + linkHTML.length;
            }
          }

          if (linkPosition === -1) return false;

          if (afterClean) {
            const afterPosition = bodyHTML.indexOf(afterClean);
            if (afterPosition === -1 || linkPosition <= afterPosition) {
              return false;
            }
          }

          if (beforeClean) {
            const beforePosition = bodyHTML.indexOf(beforeClean, linkPosition);
            if (beforePosition === -1) {
              return false;
            }
          }
        }

        return true;
      });
    }

    // 现代框架（Vue 3 / React 18 / Uni-app / Angular）及移动端全仿真交互事件链
    function _auokSimulateClick(el) {
      if (!el) return;
      try {
        const inForm = Boolean(el.closest && el.closest('form'));
        const isSubmitBtn = inForm && (el.type === 'submit' || (el.getAttribute && el.getAttribute('type') === 'submit'));
        const opts = { bubbles: true, cancelable: true, view: window, composed: true };
        if (typeof el.focus === 'function') el.focus();
        try { el.dispatchEvent(new PointerEvent('pointerdown', opts)); } catch(_) {}
        try { el.dispatchEvent(new MouseEvent('mousedown', opts)); } catch(_) {}

        // 对原生 submit 按钮跳过 TouchEvent 合成，防止 Android Chromium 手势引擎竞争阻断表单 submit 原生行为
        if (!isSubmitBtn && typeof Touch !== 'undefined' && typeof TouchEvent !== 'undefined') {
          try {
            const rect = el.getBoundingClientRect();
            const cx = rect.left + rect.width / 2;
            const cy = rect.top + rect.height / 2;
            const t = new Touch({
              identifier: Date.now(),
              target: el,
              clientX: cx,
              clientY: cy,
              pageX: cx + (window.pageXOffset || 0),
              pageY: cy + (window.pageYOffset || 0)
            });
            el.dispatchEvent(new TouchEvent('touchstart', {
              touches: [t], targetTouches: [t], changedTouches: [t], bubbles: true, cancelable: true, view: window
            }));
            el.dispatchEvent(new TouchEvent('touchend', {
              touches: [], targetTouches: [], changedTouches: [t], bubbles: true, cancelable: true, view: window
            }));
          } catch(_) {}
        }

        try { el.dispatchEvent(new PointerEvent('pointerup', opts)); } catch(_) {}
        try { el.dispatchEvent(new MouseEvent('mouseup', opts)); } catch(_) {}
        if (typeof el.click === 'function') {
          el.click();
        } else {
          try { el.dispatchEvent(new MouseEvent('click', opts)); } catch(_) {}
        }
      } catch(e) {
        try {
          if (typeof el.click === 'function') {
            el.click();
          } else {
            el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
          }
        } catch(_) {}
      }
    }
  ''';

  /// 白鹭引擎 (Egret) 与 Canvas 游戏舞台智能探测 JS 脚本
  /// 支持穿透 HTML5 Canvas 画布及同源 iframe，通过 Stage 舞台树遍历可交互节点，
  /// 并支持引擎级 touchTap 事件祖先链冒泡分发与 Canvas 屏幕物理触控合成双通道触发
  static const String _egretCanvasProbeJs = r'''
    function _auokFindEgretStage(rootObj, depth) {
      if (!rootObj || depth > 3) return null;
      try {
        if (rootObj.$hitTest || rootObj.hitTest) return rootObj;
        if (rootObj.stage && (rootObj.stage.$hitTest || rootObj.stage.hitTest)) return rootObj.stage;
        for (const k in rootObj) {
          try {
            if (k.startsWith('$') || k.indexOf('egret') !== -1 || k === 'player' || k === 'stage') {
              const res = _auokFindEgretStage(rootObj[k], depth + 1);
              if (res) return res;
            }
          } catch(_) {}
        }
      } catch(_) {}
      return null;
    }

    function _auokGetEgretContext() {
      try {
        function checkDoc(doc, win) {
          if (!doc) return null;
          const canvases = Array.from(doc.querySelectorAll('canvas'));
          for (const c of canvases) {
            let stage = _auokFindEgretStage(c, 0);
            if (stage) return { stage: stage, canvas: c, window: win };
          }
          const players = Array.from(doc.querySelectorAll('.egret-player, [data-entry-class]'));
          for (const p of players) {
            let stage = _auokFindEgretStage(p, 0);
            if (stage) {
              const c = p.querySelector('canvas') || canvases[0];
              if (c) return { stage: stage, canvas: c, window: win };
            }
          }
          if (win) {
            let stage = null;
            if (win.stage) stage = _auokFindEgretStage(win.stage, 0);
            if (!stage && win.egret) {
              if (win.egret.MainContext && win.egret.MainContext.instance && win.egret.MainContext.instance.stage) {
                stage = win.egret.MainContext.instance.stage;
              } else if (win.egret.lifecycle && win.egret.lifecycle.stage) {
                stage = win.egret.lifecycle.stage;
              } else {
                stage = _auokFindEgretStage(win.egret, 0);
              }
            }
            if (!stage && win.player) stage = _auokFindEgretStage(win.player, 0);
            if (stage && canvases.length > 0) {
              return { stage: stage, canvas: canvases[0], window: win };
            }
          }
          return null;
        }

        let ctx = checkDoc(document, typeof window !== 'undefined' ? window : null);
        if (ctx) return ctx;

        const iframes = Array.from(document.querySelectorAll('iframe'));
        for (const iframe of iframes) {
          try {
            const idoc = iframe.contentDocument || (iframe.contentWindow && iframe.contentWindow.document);
            const iwin = iframe.contentWindow;
            if (idoc) {
              ctx = checkDoc(idoc, iwin);
              if (ctx) return ctx;
            }
          } catch(_) {}
        }
      } catch(e) {
        console.warn('[Auok] Get Egret context error:', e);
      }
      return null;
    }

    function _auokScanEgretNodes(stage) {
      if (!stage) return [];
      const items = [];

      function traverse(node) {
        if (!node || node.visible === false) return;

        let rawText = node.text || (node.labelDisplay && node.labelDisplay.text) || node.label || node.title || node.prompt;
        if (typeof rawText === 'string') {
          const cleanText = rawText.trim();
          if (cleanText !== '') {
            let isClickable = Boolean(
              node.touchEnabled ||
              (node.$EventDispatcher && node.$EventDispatcher.$events && node.$EventDispatcher.$events['touchTap']) ||
              (typeof node.hasEventListener === 'function' && node.hasEventListener('touchTap'))
            );

            let p = node.parent;
            let climb = 0;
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

            let gx = Math.round(node.x || 0);
            let gy = Math.round(node.y || 0);
            if (typeof node.localToGlobal === 'function') {
              try {
                const pt = node.localToGlobal(0, 0);
                if (pt && typeof pt.x === 'number') {
                  gx = Math.round(pt.x);
                  gy = Math.round(pt.y);
                }
              } catch(_) {}
            }

            items.push({
              text: cleanText,
              rawText: rawText,
              target: node,
              globalX: gx,
              globalY: gy,
              width: node.width || (p && p.width) || 60,
              height: node.height || (p && p.height) || 30,
              isClickable: isClickable
            });
          }
        }

        if (node.$children && node.$children.length > 0) {
          for (let i = 0; i < node.$children.length; i++) traverse(node.$children[i]);
        } else if (node.numChildren && node.getChildAt) {
          for (let i = 0; i < node.numChildren; i++) traverse(node.getChildAt(i));
        }
      }

      traverse(stage);
      return items;
    }

    function _auokScrollNodeIntoView(node, stage) {
      if (!node) return false;
      try {
        let curr = node.parent;
        let scrolled = false;
        while (curr && curr !== stage) {
          // 检查 eui.Scroller 容器
          if (curr.viewport && typeof curr.viewport.scrollV !== 'undefined') {
            const vp = curr.viewport;
            const vpH = vp.height || 300;
            const maxV = Math.max(0, (vp.contentHeight || 9999) - vpH);
            const targetV = Math.max(0, Math.min(maxV, node.y - vpH / 2));
            vp.scrollV = targetV;
            if (typeof curr.stopAnimation === 'function') curr.stopAnimation();
            scrolled = true;
            break;
          }
          // 检查 egret.ScrollView 容器
          if (typeof curr.scrollTop !== 'undefined' && typeof curr.setScrollTop === 'function') {
            curr.setScrollTop(Math.max(0, node.y - 100));
            scrolled = true;
            break;
          }
          curr = curr.parent;
        }
        return scrolled;
      } catch(_) {
        return false;
      }
    }

    function _auokSimulateCanvasSwipe(canvas, direction, distance, durationMs) {
      return new Promise(function(resolve) {
        if (!canvas) return resolve(false);
        try {
          const rect = canvas.getBoundingClientRect();
          const startX = rect.left + rect.width / 2;
          const dist = distance || Math.round(rect.height * 0.65);
          let startY = 0;
          let endY = 0;

          // 真实触屏手势：向下看更多内容（即页面向下滚），手势是从下往上推（Swipe Up）
          if (direction === '向下' || direction === 'down') {
            startY = rect.top + Math.min(rect.height * 0.78, rect.height - 30);
            endY = Math.max(rect.top + 30, startY - dist);
          } else if (direction === '向上' || direction === 'up') {
            startY = rect.top + Math.max(rect.height * 0.22, 30);
            endY = Math.min(rect.bottom - 30, startY + dist);
          } else if (direction === '到底') {
            startY = rect.top + rect.height * 0.85;
            endY = rect.top + 30;
          } else if (direction === '到顶') {
            startY = rect.top + 30;
            endY = rect.top + rect.height * 0.85;
          } else {
            startY = rect.top + Math.min(rect.height * 0.78, rect.height - 30);
            endY = Math.max(rect.top + 30, startY - dist);
          }

          const steps = 14;
          const stepDuration = Math.max(8, Math.floor((durationMs || 300) / steps));
          const touchId = Date.now();

          function makeTouch(y) {
            return new Touch({
              identifier: touchId,
              target: canvas,
              clientX: startX,
              clientY: y,
              pageX: startX,
              pageY: y
            });
          }

          const startTouch = makeTouch(startY);
          canvas.dispatchEvent(new TouchEvent('touchstart', {
            touches: [startTouch],
            targetTouches: [startTouch],
            changedTouches: [startTouch],
            bubbles: true,
            cancelable: true
          }));
          canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, clientX: startX, clientY: startY }));

          let currentStep = 0;
          const timer = setInterval(function() {
            currentStep++;
            const p = currentStep / steps;
            const ease = 1 - Math.pow(1 - p, 2);
            const currY = startY + (endY - startY) * ease;

            const moveTouch = makeTouch(currY);
            canvas.dispatchEvent(new TouchEvent('touchmove', {
              touches: [moveTouch],
              targetTouches: [moveTouch],
              changedTouches: [moveTouch],
              bubbles: true,
              cancelable: true
            }));
            canvas.dispatchEvent(new PointerEvent('pointermove', { bubbles: true, clientX: startX, clientY: currY }));

            if (currentStep >= steps) {
              clearInterval(timer);
              const endTouch = makeTouch(endY);
              canvas.dispatchEvent(new TouchEvent('touchend', {
                touches: [],
                targetTouches: [],
                changedTouches: [endTouch],
                bubbles: true,
                cancelable: true
              }));
              canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: startX, clientY: endY }));
              resolve(true);
            }
          }, stepDuration);
        } catch(err) {
          console.warn('[Auok] Canvas swipe error:', err);
          resolve(false);
        }
      });
    }

    function _auokTriggerEgretClick(ctx, foundItem) {
      if (!ctx || !ctx.canvas || !foundItem || !foundItem.target) return false;
      const canvas = ctx.canvas;
      const stage = ctx.stage;
      const win = ctx.window || window;
      const doc = canvas.ownerDocument || document;
      const targetNode = foundItem.target;

      // 智能检测：若目标位于舞台或可视视口之外，自动将其滚入视野中央
      const isOutOfScreen = (foundItem.globalY < 0 || foundItem.globalY > (stage.stageHeight || 2000));
      if (isOutOfScreen) {
        _auokScrollNodeIntoView(targetNode, stage);
      }

      const rect = canvas.getBoundingClientRect();
      const stageW = (stage && stage.stageWidth) ? stage.stageWidth : (canvas.width || rect.width);
      const stageH = (stage && stage.stageHeight) ? stage.stageHeight : (canvas.height || rect.height);
      const scaleX = rect.width / stageW;
      const scaleY = rect.height / stageH;

      const itemW = foundItem.width || 40;
      const itemH = foundItem.height || 25;
      const clientX = rect.left + (foundItem.globalX + itemW / 2) * scaleX;
      const clientY = rect.top + (foundItem.globalY + itemH / 2) * scaleY;

      let success = false;

      // 通道 A：引擎级 touchTap 事件直接派发 + 沿着 parent 链向上逐级冒泡分发
      try {
        let event = null;
        if (typeof win !== 'undefined' && win.egret && win.egret.TouchEvent) {
          event = new win.egret.TouchEvent(win.egret.TouchEvent.TOUCH_TAP, true, true);
        } else {
          event = {
            type: 'touchTap',
            bubbles: true,
            cancelable: true,
            target: targetNode,
            currentTarget: targetNode,
            $isDefaultPrevented: false
          };
        }

        let curr = targetNode;
        while (curr) {
          try {
            if (typeof curr.dispatchEvent === 'function') {
              curr.dispatchEvent(event);
              success = true;
            }
          } catch(_) {}
          if (curr === stage || curr.$stage) break;
          curr = curr.parent;
        }

        try {
          if (stage && typeof stage.$hitTest === 'function') {
            const hitTarget = stage.$hitTest(foundItem.globalX + itemW / 2, foundItem.globalY + itemH / 2);
            if (hitTarget && hitTarget !== targetNode && typeof hitTarget.dispatchEvent === 'function') {
              hitTarget.dispatchEvent(event);
              success = true;
            }
          }
        } catch(_) {}
      } catch (_) {}

      // 通道 B & C：Canvas 屏幕物理触控与指针事件全合成
      try {
        if (typeof Touch !== 'undefined' && typeof TouchEvent !== 'undefined') {
          const touchObj = new Touch({
            identifier: Date.now(),
            target: canvas,
            clientX: clientX,
            clientY: clientY,
            pageX: clientX + (win.pageXOffset || 0),
            pageY: clientY + (win.pageYOffset || 0)
          });
          canvas.dispatchEvent(new TouchEvent('touchstart', {
            touches: [touchObj],
            targetTouches: [touchObj],
            changedTouches: [touchObj],
            bubbles: true,
            cancelable: true
          }));
          win.setTimeout(() => {
            canvas.dispatchEvent(new TouchEvent('touchend', {
              touches: [],
              targetTouches: [],
              changedTouches: [touchObj],
              bubbles: true,
              cancelable: true
            }));
          }, 40);
        }

        const opts = { bubbles: true, cancelable: true, clientX: clientX, clientY: clientY, view: win };
        try { canvas.dispatchEvent(new PointerEvent('pointerdown', opts)); } catch(_) {}
        try { canvas.dispatchEvent(new MouseEvent('mousedown', opts)); } catch(_) {}
        try { canvas.dispatchEvent(new PointerEvent('pointerup', opts)); } catch(_) {}
        try { canvas.dispatchEvent(new MouseEvent('mouseup', opts)); } catch(_) {}
        try { canvas.dispatchEvent(new MouseEvent('click', opts)); } catch(_) {}
        success = true;
      } catch(_) {}

      return success;
    }

    // 挂载全局辅助函数供自定义JS或控制台直接调用
    if (typeof window !== 'undefined') {
      window.__auok_egret_ready = true;
      window.scanEgretElements = function() {
        const ctx = _auokGetEgretContext();
        return ctx ? _auokScanEgretNodes(ctx.stage) : [];
      };

      window.swipeVirtual = function(direction, distance) {
        const ctx = _auokGetEgretContext();
        if (ctx && ctx.canvas) {
          return _auokSimulateCanvasSwipe(ctx.canvas, direction || '向下', distance || 450, 320);
        }
        return Promise.resolve(false);
      };
      window.scrollEgret = window.swipeVirtual;

      window.clickVirtual = function(keyword, exact) {
        const ctx = _auokGetEgretContext();
        if (!ctx) {
          console.warn('[Auok] 未探测到白鹭引擎 (Egret) 舞台');
          return false;
        }
        const nodes = _auokScanEgretNodes(ctx.stage);
        if (!nodes || nodes.length === 0) return false;

        function normalize(s) { return (s || '').replace(/\s+/g, ''); }
        const targetClean = normalize(keyword);

        let match = nodes.find(n => {
          const itemClean = normalize(n.text);
          return itemClean === targetClean;
        });

        if (!match && !exact) {
          match = nodes.find(n => {
            const itemClean = normalize(n.text);
            return itemClean.includes(targetClean) || n.text.includes(keyword);
          });
        }

        if (!match) {
          console.warn('[Auok] 白鹭舞台内未找到包含文字的目标:', keyword);
          return false;
        }
        return _auokTriggerEgretClick(ctx, match);
      };
    }
  ''';

  /// 轻量白鹭 (Egret)/Canvas 游戏特征探测脚本
  static const String egretDetectJs =
      '!!(window.egret||window.player||document.querySelector("canvas,.egret-player")||Array.prototype.some.call(document.getElementsByTagName("iframe"),function(f){try{var w=f.contentWindow,d=f.contentDocument||(w&&w.document);return !!(w&&(w.egret||w.player)||d&&d.querySelector("canvas,.egret-player"));}catch(_){return false;}}))';

  /// 公开白鹭引擎与 Canvas 游戏智能探测 JS 脚本，按标签页/页面特征自动按需注入
  static const String egretCanvasProbeJs = _egretCanvasProbeJs;

  Future<_StepExecutionResult> _executeClickScript(
      InAppWebViewController controller, Script script,
      {Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged,
      VoidCallback? onEgretDetected,
      bool Function()? isCancelled}) async {
    final params = script.getClickParams();
    final clickText = params['点击文本'] ?? '';
    final skipWhenNotFound = params['未找到时跳过'] as bool? ?? true;

    bool stepTriggeredNav = false;
    String? stepNavMark;
    String? stepPreUrl;
    String? lastFailureReason;

    final navMark = 'nav_${DateTime.now().microsecondsSinceEpoch}';
    final cfgJson = jsonEncode({
      'triggerText': params['出现文字'] ?? '',
      'clickText': clickText,
      'exactMatch': params['完全匹配'] ?? false,
      'afterText': params['在此之后'] ?? '',
      'beforeText': params['在此之前'] ?? '',
      'selectionIndex': params['多个筛选'] ?? 1,
      'navMark': navMark,
    });
    // 优先使用页面内缓存函数（~150B 指令），仅首次加载或跨页后按需注入一次工具函数（~15KB）
    final cachedCallJs =
        'window.__auok_helpers_v===$_clickHelpersVersion?window._auokExecuteClick($cfgJson):"__NEED_INIT__"';
    final initAndCallJs =
        '(function(){$_installClickHelpersJs return window._auokExecuteClick($cfgJson);})()';

    bool egretInjectedInStep = false;
    final timeout = _getElementWaitTimeout(script);

    Future<bool> attemptOnce() async {
      dynamic rawResult =
          await controller.evaluateJavascript(source: cachedCallJs);
      if (rawResult != null) {
        final probeStr = rawResult.toString().trim();
        if (probeStr == '__NEED_INIT__' || probeStr == '"__NEED_INIT__"') {
          rawResult =
              await controller.evaluateJavascript(source: initAndCallJs);
        }
      }
      if (rawResult == null) return false;
      var rawStr = rawResult.toString().trim();
      if (rawStr == 'true') {
        return true;
      }
      try {
        var parsed = jsonDecode(rawStr);
        if (parsed is Map &&
            parsed['reason'] == 'need_egret_probe' &&
            !egretInjectedInStep) {
          // 惰性检测到 Canvas/Egret 页面时，仅首次自动补注入白鹭探针并立即复试一次
          egretInjectedInStep = true;
          onEgretDetected?.call();
          await controller.evaluateJavascript(source: egretCanvasProbeJs);
          rawResult =
              await controller.evaluateJavascript(source: cachedCallJs);
          if (rawResult == null) return false;
          rawStr = rawResult.toString().trim();
          if (rawStr == 'true') return true;
          parsed = jsonDecode(rawStr);
        }
        if (parsed is Map) {
          if (parsed['success'] == true) {
            if (parsed['isNavTrigger'] == true) {
              stepTriggeredNav = true;
            }
            if (parsed['navMark'] != null) {
              stepNavMark = parsed['navMark'].toString();
            }
            if (parsed['preUrl'] != null) {
              stepPreUrl = parsed['preUrl'].toString();
            }
            return true;
          } else {
            lastFailureReason = parsed['reason']?.toString();
          }
        }
      } catch (_) {}
      return false;
    }

    bool success = await _pollUntilSuccess(attemptOnce,
        timeout: timeout, isCancelled: isCancelled);

    // 若因网页刚发起跳转尚未解析出 document.body (dom_loading) 而未命中，短窗微等待至 body 解析就绪，避免误判"未找到目标"
    if (!success && lastFailureReason == 'dom_loading') {
      final domWaitWatch = Stopwatch()..start();
      while (domWaitWatch.elapsedMilliseconds < 2500) {
        if (isCancelled?.call() ?? false) break;
        await Future.delayed(const Duration(milliseconds: 12));
        lastFailureReason = null;
        if (await attemptOnce()) {
          success = true;
          break;
        }
        if (lastFailureReason != 'dom_loading') {
          break;
        }
      }
    }

    if (success) {
      return _StepExecutionResult(
        success: true,
        isNavTrigger: stepTriggeredNav,
        navMark: stepNavMark,
        preUrl: stepPreUrl,
      );
    }

    // 未找到点击目标
    final targetDesc = clickText.trim().isEmpty ? '任意链接' : clickText;
    if (skipWhenNotFound) {
      final msg = lastFailureReason == 'trigger_not_met'
          ? '前置条件未满足 [${params['出现文字'] ?? ''}]，已跳过'
          : '未找到目标 [$targetDesc]，已跳过';
      return _StepExecutionResult(
        success: true,
        isSkipped: true,
        message: msg,
      );
    } else {
      final msg = lastFailureReason == 'trigger_not_met'
          ? '前置条件未满足 [${params['出现文字'] ?? ''}]'
          : '未找到目标 [$targetDesc]';
      onStatusChanged?.call(ScriptStatus.failure, msg, null);
      return const _StepExecutionResult(success: false);
    }
  }

  /// 生成「输入框提交」脚本的 JS 执行代码
  String buildFormSubmitScriptLogic(Map<String, dynamic> params) {
    final formData = params['表单数据'] as Map<String, dynamic>? ?? {};
    final buttonText = params['提交按钮文字'] as String? ?? '提交';
    final multipleSelection = params['多个筛选'] as int? ?? 1;
    final enableRegex = params['启用正则'] as bool? ?? false;
    final submitCurrentWhenEmpty = params['输入空以当前值提交'] as bool? ?? false;

    // 启用正则时，仅对非空输入值按规则生成随机字符串
    final Map<String, dynamic> processedFormData = Map.from(formData);
    if (enableRegex) {
      processedFormData.forEach((key, value) {
        if (value is String && value.isNotEmpty) {
          processedFormData[key] = _generateStringFromPattern(value);
        }
      });
    }

    final jsonFormData = jsonEncode(processedFormData);
    final jsonButtonText = jsonEncode(buttonText);

    return '''
        (function() {
          $_highlightJs
          try {
            const formData = $jsonFormData;
            const buttonText = $jsonButtonText;
            const multipleSelection = $multipleSelection;
            const submitCurrentWhenEmpty = $submitCurrentWhenEmpty;
            let filledCount = 0;
            
            // 按多个筛选参数查找目标表单
            const forms = document.querySelectorAll('form');
            let targetForm = null;
            
            if (forms.length > 0) {
              if (multipleSelection === 0) {
                // 随机选择
                const randomIndex = Math.floor(Math.random() * forms.length);
                targetForm = forms[randomIndex];
              } else if (multipleSelection > 0) {
                // 正向索引 (从 1 开始)
                const index = multipleSelection - 1;
                if (index < forms.length) targetForm = forms[index];
              } else {
                // 倒数索引
                const index = forms.length + multipleSelection;
                if (index >= 0) targetForm = forms[index];
              }
            }
            
            function escapeAttr(val) {
              return String(val).replace(/\\\\/g, '\\\\\\\\').replace(/'/g, "\\\\'");
            }

            // 在指定作用域内查找表单控件 (name / id / placeholder)
            function findInput(fieldName, scope) {
              const escaped = escapeAttr(fieldName);
              return scope.querySelector("[name='" + escaped + "']") || 
                     scope.querySelector("[id='" + escaped + "']") ||
                     scope.querySelector("[placeholder='" + escaped + "']");
            }

            // 查找单选组当前已选中的元素（若无选中则回退第一个）
            function findCurrentTarget(fieldName, defaultInput, scope) {
              if (defaultInput && defaultInput.type === 'radio' && defaultInput.name) {
                const escapedName = escapeAttr(defaultInput.name);
                const checkedRadio = scope.querySelector("input[type='radio'][name='" + escapedName + "']:checked") ||
                                     document.querySelector("input[type='radio'][name='" + escapedName + "']:checked");
                if (checkedRadio) return checkedRadio;
              }
              return defaultInput;
            }

            const scope = targetForm || document;
            let lastFilledInput = null;
            const entries = Object.entries(formData);

            for (const [fieldName, value] of entries) {
              let input = findInput(fieldName, scope) || (scope !== document ? findInput(fieldName, document) : null);
              
              if (input && input.type !== 'hidden' && input.type !== 'submit') {
                const isEmptyValue = (value === null || value === undefined || String(value) === '');
                if (submitCurrentWhenEmpty && isEmptyValue) {
                  // 输入为空且勾选“输入空以当前值提交”：保留页面原有/当前选中值不覆盖
                  const currentEl = findCurrentTarget(fieldName, input, scope);
                  lastFilledInput = currentEl;
                  filledCount++;
                  continue;
                }

                try { if (typeof input.focus === 'function') input.focus(); } catch(_) {}
                try {
                  const proto = Object.getPrototypeOf(input);
                  const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
                  if (setter) {
                    setter.call(input, value);
                  } else {
                    input.value = value;
                  }
                } catch (_) {
                  input.value = value;
                }
                input.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
                input.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
                try { if (typeof input.blur === 'function') input.blur(); } catch(_) {}
                lastFilledInput = input;
                filledCount++;
              }
            }
            
            // 当已处理字段或勾选“输入空以当前值提交”且未指定字段时，直接按页面当前值提交
            const canSubmit = filledCount > 0 || (submitCurrentWhenEmpty && entries.length === 0);
            if (canSubmit) {
              const enterTarget = lastFilledInput || scope.querySelector('input:not([type="hidden"]):not([type="submit"]), textarea, select');
              // 若指定为 Enter键提交，优先在目标输入框上派发回车键事件
              if (buttonText === 'Enter键提交' && enterTarget) {
                try {
                  const keyOpts = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true };
                  enterTarget.dispatchEvent(new KeyboardEvent('keydown', keyOpts));
                  enterTarget.dispatchEvent(new KeyboardEvent('keypress', keyOpts));
                  enterTarget.dispatchEvent(new KeyboardEvent('keyup', keyOpts));
                } catch(_) {}
              }

              let submitBtn = null;
              const btnSelector = 'button, input[type="submit"], input[type="button"], input[type="image"], [role="button"], a, [onclick]';
              function findSubmitButtonIn(rootScope) {
                const candidates = Array.from(rootScope.querySelectorAll(btnSelector));
                const visiblePool = candidates.filter(_auokIsVisible);
                const pool = visiblePool.length > 0 ? visiblePool : candidates;
                // 优先精确匹配，其次包含匹配
                return pool.find(btn => {
                  const text = (btn.innerText || btn.textContent || btn.value || '').trim();
                  return text === buttonText.trim();
                }) || pool.find(btn => {
                  const text = (btn.innerText || btn.textContent || btn.value || '').trim();
                  return buttonText.trim() && text.includes(buttonText.trim());
                });
              }

              // 优先在目标表单内查找提交按钮，未找到则回退至全文档查找（兼容按钮在 form 外部的弹窗/SPA 布局）
              const btnScope = targetForm || document;
              submitBtn = findSubmitButtonIn(btnScope);
              if (!submitBtn && btnScope !== document) {
                submitBtn = findSubmitButtonIn(document);
              }
              
              if (submitBtn) {
                _auokSimulateClick(submitBtn);
                return true;
              } else if (targetForm) {
                try {
                  if (typeof targetForm.requestSubmit === 'function') {
                    targetForm.requestSubmit();
                  } else {
                    HTMLFormElement.prototype.submit.call(targetForm);
                  }
                } catch (e) {
                  try {
                    HTMLFormElement.prototype.submit.call(targetForm);
                  } catch (e2) {}
                }
                return true;
              } else if (buttonText === 'Enter键提交' && enterTarget) {
                return true;
              }
            }
            
            return false;
          } catch (e) {
            console.error(e);
            return false;
          }
        })();
      ''';
  }

  Future<bool> _executeFormSubmit(
      InAppWebViewController controller, Script script,
      {bool Function()? isCancelled}) async {
    final params = script.params;
    if (params.isEmpty) return false;

    final formData = params['表单数据'] as Map<String, dynamic>? ?? {};
    final submitCurrentWhenEmpty = params['输入空以当前值提交'] as bool? ?? false;

    if (formData.isEmpty && !submitCurrentWhenEmpty) return false;

    final jsSource = buildFormSubmitScriptLogic(params);

    return await _pollUntilSuccess(() async {
      final result = await controller.evaluateJavascript(source: jsSource);

      return result.toString() == 'true';
    }, timeout: _getStepTimeout(script), isCancelled: isCancelled);
  }

  Future<bool> _executeCustomJs(
      InAppWebViewController controller, Script script,
      {bool Function()? isEgretGameTab,
      Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged,
      bool Function()? isCancelled}) async {
    final jsContent = script.params['js内容'] ?? script.params['代码'] ?? '';
    if (jsContent.isEmpty) return true; // 空脚本视为成功

    final timeout = _getStepTimeout(script);
    String lastErrorMsg = '执行失败';
    String lastSuccessInfo = '执行成功';
    final needsEgretProbe = (isEgretGameTab?.call() ?? false) ||
        jsContent.contains('Virtual') ||
        jsContent.contains('Egret') ||
        jsContent.contains('egret') ||
        jsContent.contains('scrollEgret');
    final egretInclude = needsEgretProbe ? _egretCanvasProbeJs : '';

    final jsWrapper = '''
      (async function() {
        try {
          $_highlightJs
          $egretInclude

          // 执行用户自定义 JS，支持同步与 await 异步 Promise
          const __auok_exec_result = await (async function() {
            $jsContent
          })();

          // 若用户显式返回 false，则认定为未达成目标 (如未找到游戏内目标元素)
          if (__auok_exec_result === false) {
            return JSON.stringify({ ok: false, message: '脚本执行结果为 false (如未找到目标虚拟元素)' });
          }
          return JSON.stringify({ ok: true, result: String(__auok_exec_result !== undefined ? __auok_exec_result : '执行成功') });
        } catch (err) {
          console.error('Custom JS execution error:', err);
          return JSON.stringify({ ok: false, error: err ? (err.stack || err.message || String(err)) : '执行异常' });
        }
      })();
    ''';

    // 智能微轮询：在指定超时时间内（默认 5 秒）重试执行，若页面正在异步渲染/组件挂载，自动在元素出现瞬间秒级捕获！
    final success = await _pollUntilSuccess(() async {
      try {
        final result = await controller.evaluateJavascript(source: jsWrapper);
        if (result != null) {
          final decoded = jsonDecode(result.toString());
          if (decoded is Map) {
            if (decoded['ok'] == true) {
              lastSuccessInfo = decoded['result']?.toString() ?? '执行成功';
              return true;
            } else {
              lastErrorMsg = decoded['error']?.toString() ??
                  decoded['message']?.toString() ??
                  '执行失败';
              return false;
            }
          }
        }
        return result.toString() == 'true';
      } catch (e) {
        lastErrorMsg = e.toString();
        return false;
      }
    }, timeout: timeout, isCancelled: isCancelled);

    if (success) {
      onStatusChanged?.call(ScriptStatus.success, 'JS执行完成: $lastSuccessInfo', null);
      return true;
    } else {
      onStatusChanged?.call(ScriptStatus.failure, 'JS执行未成功: $lastErrorMsg', null);
      return false;
    }
  }

  static const String _clickHelpersVersion = '5';

  /// 页面级点击执行器缓存安装脚本：仅注入轻量 DOM 辅助函数（白鹭探针按页面特征自动惰性加载）
  static String get clickHelpersInstallJs => '''
    (function() {
      if (window.__auok_helpers_v === $_clickHelpersVersion && typeof window._auokExecuteClick === 'function') return;
      $_highlightJs
      window._auokExecuteClick = function(cfg) {
        ${_buildClickScriptBody(
          triggerTextExpr: 'cfg.triggerText || ""',
          clickTextExpr: 'cfg.clickText || ""',
          exactMatchExpr: '!!cfg.exactMatch',
          afterTextExpr: 'cfg.afterText || ""',
          beforeTextExpr: 'cfg.beforeText || ""',
          selectionIndexExpr: '(cfg.selectionIndex !== undefined && cfg.selectionIndex !== null) ? cfg.selectionIndex : 1',
          navMarkExpr: 'cfg.navMark || ""',
        )}
      };
      window.__auok_helpers_v = $_clickHelpersVersion;
    })();
  ''';

  String get _installClickHelpersJs => clickHelpersInstallJs;

  String _buildClickScriptLogic(Map<String, dynamic> params,
      {String? navMark}) {
    final triggerTextJson = jsonEncode(params['出现文字'] ?? '');
    final clickTextJson = jsonEncode(params['点击文本'] ?? '');
    final exactMatch = params['完全匹配'] ?? false;
    final afterTextJson = jsonEncode(params['在此之后'] ?? '');
    final beforeTextJson = jsonEncode(params['在此之前'] ?? '');
    final selectionIndex = params['多个筛选'] ?? 1;
    final navMarkJson = jsonEncode(navMark ?? '');

    // Unified logic: Always use Expert Mode features with Fuzzy Matching and on-demand Egret fallback
    return '''
      $_highlightJs
      ${_buildClickScriptBody(
        triggerTextExpr: triggerTextJson,
        clickTextExpr: clickTextJson,
        exactMatchExpr: '$exactMatch',
        afterTextExpr: afterTextJson,
        beforeTextExpr: beforeTextJson,
        selectionIndexExpr: '$selectionIndex',
        navMarkExpr: navMarkJson,
      )}
    ''';
  }

  /// 生成点击匹配与导航检测核心 JS 逻辑（供内联注入与页面缓存函数共用）
  static String _buildClickScriptBody({
    required String triggerTextExpr,
    required String clickTextExpr,
    required String exactMatchExpr,
    required String afterTextExpr,
    required String beforeTextExpr,
    required String selectionIndexExpr,
    required String navMarkExpr,
  }) {
    return '''
      function _tryEgretFallback() {
        if (typeof _auokGetEgretContext !== 'function' || typeof _auokScanEgretNodes !== 'function') {
          return _auokHasCanvasGameCandidate() ? 'need_egret' : 'not_found';
        }
        const ctx = _auokGetEgretContext();
        if (!ctx) return 'not_found';
        const egretNodes = _auokScanEgretNodes(ctx.stage);
        if (!egretNodes || egretNodes.length === 0) return 'not_found';

        function normalize(s) {
          return (s || '').replace(/\\s+/g, '');
        }

        // 阶段一：去空格全等匹配（若点击文本留空，则退化为全部可见白鹭节点）
        let matchedEgret = clickTexts.length === 0
          ? egretNodes
          : egretNodes.filter(item => {
              const itemClean = normalize(item.text);
              return clickTexts.some(cText => {
                const targetClean = normalize(cText);
                return itemClean === targetClean;
              });
            });

        // 阶段二：若全等未中，自动回退到模糊包含匹配（无论是否勾选完全匹配，确保游戏按钮不因多空格/换行失败）
        if (clickTexts.length > 0 && matchedEgret.length === 0) {
          matchedEgret = egretNodes.filter(item => {
            const itemClean = normalize(item.text);
            return clickTexts.some(cText => {
              const targetClean = normalize(cText);
              return itemClean.includes(targetClean) || item.text.includes(cText);
            });
          });
        }

        if (matchedEgret.length === 0) return 'not_found';

        // 优先可交互/带监听器或按钮容器的节点
        const clickables = matchedEgret.filter(item => item.isClickable);
        const candidatePool = clickables.length > 0 ? clickables : matchedEgret;

        const selectionIndex = $selectionIndexExpr;
        let targetIndex = 0;
        if (selectionIndex === 0) {
          targetIndex = Math.floor(Math.random() * candidatePool.length);
        } else if (selectionIndex > 0) {
          targetIndex = Math.min(selectionIndex - 1, candidatePool.length - 1);
        } else {
          targetIndex = Math.max(0, candidatePool.length + selectionIndex);
        }

        const found = candidatePool[targetIndex];
        if (found) {
          return _auokTriggerEgretClick(ctx, found) ? 'ok' : 'not_found';
        }
        return 'not_found';
      }

      function _auokIsClickableElement(el) {
        if (!el) return false;
        try {
          const clickableAncestor = el.closest
            ? el.closest('a[href], a[onclick], button:not([disabled]), input[type="button"]:not([disabled]), input[type="submit"]:not([disabled]), input[type="reset"]:not([disabled]), [role="button"], [onclick]')
            : null;
          if (clickableAncestor && _auokIsVisible(clickableAncestor)) return true;
          if (typeof el.onclick === 'function') return true;
          if (el.tagName === 'A' && el.hasAttribute && el.hasAttribute('href')) return true;
          if (typeof window !== 'undefined' && typeof window.getComputedStyle === 'function') {
            const st = window.getComputedStyle(el);
            if (st && st.cursor === 'pointer') return true;
          }
        } catch(_) {}
        return false;
      }

      // 目标文字判断（支持半角 ; 与全角 ； 分隔；留空时匹配页面所有链接）
      const clickTexts = ($clickTextExpr).split(/[;；]/).map(t => t.trim()).filter(t => t);

      // 页面正在跨页切换且主文档 <body> 尚未解析出来时明确反馈 dom_loading，避免极速模式误报“未找到目标”
      if (!document.body || document.readyState === 'loading') {
        return JSON.stringify({ success: false, reason: 'dom_loading', isNavTrigger: false });
      }

      // 出现文字校验（同时检测普通 DOM 文本与 Canvas 白鹭游戏舞台）
      const triggerTexts = ($triggerTextExpr).split(/[;；]/).filter(t => t.trim());
      if (triggerTexts.length > 0) {
        const pageText = (document.body && document.body.textContent) ? document.body.textContent : '';
        let hasText = triggerTexts.some(text => 
          text && pageText.includes(text.trim())
        );
        if (!hasText) {
          if (typeof _auokGetEgretContext === 'function' && typeof _auokScanEgretNodes === 'function') {
            const ctx = _auokGetEgretContext();
            if (ctx) {
              const egretNodes = _auokScanEgretNodes(ctx.stage);
              hasText = triggerTexts.some(text =>
                egretNodes.some(n => n.text && n.text.includes(text.trim()))
              );
            }
          } else if (_auokHasCanvasGameCandidate()) {
            return JSON.stringify({ success: false, reason: 'need_egret_probe', isNavTrigger: false });
          }
        }
        if (!hasText) return JSON.stringify({ success: false, reason: 'trigger_not_met', isNavTrigger: false });
      }

      const afterText = ($afterTextExpr).trim();
      const beforeText = ($beforeTextExpr).trim();
      const exactMatch = $exactMatchExpr;
      let usedFastPath = false;
      let matchedLinks = [];
      if (clickTexts.length === 0) {
        // 留空模式：匹配页面上所有可见链接（按文档流顺序，后续仍受位置筛选与多个筛选控制）
        matchedLinks = Array.from(document.querySelectorAll('a[href], a[onclick]')).filter(el => {
          if (!_auokIsVisible(el)) return false;
          const href = (el.getAttribute('href') || '').trim();
          const hasOnclick = el.hasAttribute('onclick') || typeof el.onclick === 'function';
          return hasOnclick || href.length > 0;
        });
      } else {
        // 零回流快速通道：先只查原生可交互元素，用 textContent 匹配后再对极少数命中节点做可见性与位置校验
        const fastSelectors = 'a, button, input[type="submit"], input[type="button"], input[type="reset"], [role="button"], [onclick]';
        const fastNodes = document.querySelectorAll(fastSelectors);
        for (let i = 0; i < fastNodes.length; i++) {
          const el = fastNodes[i];
          const raw = el.tagName === 'INPUT' ? (el.value || '') : (el.textContent || '');
          const trimmed = raw.trim();
          if (!trimmed) continue;
          let hit = false;
          for (let k = 0; k < clickTexts.length; k++) {
            const cText = clickTexts[k];
            if (exactMatch ? trimmed === cText : trimmed.includes(cText)) {
              hit = true;
              break;
            }
          }
          if (hit && _auokIsVisible(el)) {
            matchedLinks.push(el);
          }
        }

        if (matchedLinks.length > 1) {
          const leafMatched = [];
          for (let i = 0; i < matchedLinks.length; i++) {
            const el = matchedLinks[i];
            let isContainerOfOther = false;
            for (let j = 0; j < matchedLinks.length; j++) {
              if (i !== j && el.contains(matchedLinks[j])) {
                isContainerOfOther = true;
                break;
              }
            }
            if (!isContainerOfOther) {
              leafMatched.push(el);
            }
          }
          if (leafMatched.length > 0) {
            matchedLinks = leafMatched;
          }
        }

        if (matchedLinks.length > 0 && (afterText || beforeText)) {
          matchedLinks = _auokFilterByPosition(matchedLinks, afterText, beforeText);
        }

        if (matchedLinks.length > 0) {
          usedFastPath = true;
        } else {
          // 兜底通道：优先从常见可交互与文本容器节点中检索，兼容 cursor:pointer 普通标签或 innerText 差异场景
          const candidateSelectors = 'a, button, input, [role="button"], [onclick], label, span, p, h1, h2, h3, h4, h5, h6, li, td, th, b, strong, em, div';
          const allElements = Array.from(document.querySelectorAll(candidateSelectors));

          // Filter by text content
          matchedLinks = allElements.filter(el => {
            const text = (typeof el.innerText === 'string' && (el.innerText.length > 0 || !_auokIsVisible(el)))
              ? el.innerText
              : (el.innerText || el.textContent || el.value || '');

            return clickTexts.some(cText => {
              if (exactMatch) {
                return text.trim() === cText;
              } else {
                return text.includes(cText);
              }
            });
          });

          // 优先保留可见元素（防止 display:none 隐藏弹窗/响应式隐藏按钮抢占点击）
          if (matchedLinks.length > 0) {
            const visibleMatched = matchedLinks.filter(_auokIsVisible);
            if (visibleMatched.length > 0) {
              matchedLinks = visibleMatched;
            }
          }

          // 高效剪枝：优先保留最深层匹配节点（避免误点外层大包裹容器）
          if (matchedLinks.length > 1) {
            const leafMatched = [];
            for (let i = 0; i < matchedLinks.length; i++) {
              const el = matchedLinks[i];
              let isContainerOfOther = false;
              for (let j = 0; j < matchedLinks.length; j++) {
                if (i !== j && el.contains(matchedLinks[j])) {
                  isContainerOfOther = true;
                  break;
                }
              }
              if (!isContainerOfOther) {
                leafMatched.push(el);
              }
            }
            if (leafMatched.length > 0) {
              matchedLinks = leafMatched;
            }
          }

          // 优先过滤真正可点击的文字元素（防止上方纯文本说明文字抢占后方真实链接/按钮）
          if (matchedLinks.length > 0) {
            const clickableMatched = matchedLinks.filter(_auokIsClickableElement);
            if (clickableMatched.length > 0) {
              matchedLinks = clickableMatched;
            }
          }
        }
      }

      // Filter by position constraints if specified
      if (!usedFastPath && (afterText || beforeText)) {
        matchedLinks = _auokFilterByPosition(matchedLinks, afterText, beforeText);
      }
      
      // 若常规 DOM 树中未匹配到，仅当已安装或探测到 Canvas/白鹭特征时触发虚拟穿透探针
      if (matchedLinks.length === 0) {
        const egretRes = _tryEgretFallback();
        if (egretRes === 'need_egret') {
          return JSON.stringify({ success: false, reason: 'need_egret_probe', isNavTrigger: false });
        }
        return JSON.stringify({ success: egretRes === 'ok', reason: egretRes === 'ok' ? null : 'target_not_found', isNavTrigger: false });
      }

      // Apply selection index
      const selectionIndex = $selectionIndexExpr;
      let targetIndex = 0;
      
      if (selectionIndex === 0) {
        // Random selection
        targetIndex = Math.floor(Math.random() * matchedLinks.length);
      } else if (selectionIndex > 0) {
        // Positive index (1-based)
        targetIndex = Math.min(selectionIndex - 1, matchedLinks.length - 1);
      } else {
        // Negative index (-1 means last)
        targetIndex = Math.max(0, matchedLinks.length + selectionIndex);
      }
      
      const targetElement = matchedLinks[targetIndex];
      if (targetElement) {
        const closestBtn = targetElement.closest
          ? targetElement.closest('button, input[type="submit"], input[type="button"], input[type="reset"], [role="button"]')
          : null;
        const clickTarget = closestBtn || targetElement;

        // 智能侦测是否触发跨页导航（如原生 <a> 链接、表单 submit 按钮等）
        const anchor = targetElement.closest('a');
        let isNav = false;
        if (anchor) {
          const href = (anchor.getAttribute('href') || '').trim();
          const hrefLower = href.toLowerCase();
          if (href && !href.startsWith('#') && !hrefLower.startsWith('javascript:')) {
            isNav = true;
          }
        }
        if (!isNav) {
          const submitEl = targetElement.closest('button, input[type="submit"]') || targetElement;
          const form = submitEl.closest ? submitEl.closest('form') : null;
          const isSubmit = submitEl.type === 'submit' || (submitEl.getAttribute && submitEl.getAttribute('type') === 'submit');
          if (form && isSubmit) {
            isNav = true;
          }
        }

        const _auokNavMark = $navMarkExpr;
        const _auokPreHref = location.href;
        if (_auokNavMark) window.__auok_nav_mark = _auokNavMark;
        let _auokUnloading = false;
        const _auokUnloadHandler = function() { _auokUnloading = true; };
        window.addEventListener('beforeunload', _auokUnloadHandler, { once: true });

        _auokSimulateClick(clickTarget);
        // 若自身不是链接但父级或祖父级为 <a> 则联动触发（若 clickTarget 已是 anchor 则不重复触发）
        if (anchor && anchor !== clickTarget) {
          const anchorHref = (anchor.getAttribute('href') || '').trim();
          // 仅当 anchor 具备有效外部地址且非 # 锚点时，且 clickTarget 并非原生按钮/输入框时联动，避免双重点击竞争与锚点重置
          if (anchorHref && !anchorHref.startsWith('#') && !anchorHref.startsWith('javascript:')) {
            const isNativeBtn = clickTarget.tagName === 'BUTTON' || clickTarget.tagName === 'INPUT';
            if (!isNativeBtn) {
              _auokSimulateClick(anchor);
            }
          }
        }
        window.removeEventListener('beforeunload', _auokUnloadHandler);
        if (_auokUnloading || location.href !== _auokPreHref) {
          isNav = true;
        }
        return JSON.stringify({ success: true, isNavTrigger: isNav, navMark: _auokNavMark, preUrl: _auokPreHref });
      }
      
      return JSON.stringify({ success: false, reason: 'target_not_found', isNavTrigger: false });
    ''';
  }

  String _normalizeUrl(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return '';
    return BrowserProvider.normalizeUrl(trimmed);
  }

  Future<bool> _executeNavigate(
      InAppWebViewController controller, Script script) async {
    final rawUrl = script.params['网址'] as String? ?? '';
    final url = _normalizeUrl(rawUrl);
    if (url.isEmpty) return false;

    try {
      await controller.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
      return true;
    } catch (e) {
      debugPrint('Navigate error: $e');
      return false;
    }
  }

  Future<_StepExecutionResult> _executeClickImage(
      InAppWebViewController controller, Script script,
      {Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged,
      bool Function()? isCancelled}) async {
    final imageSrc = script.params['图片地址'] as String? ?? '';
    final multipleSelection = script.params['多个筛选'] as int? ?? 1;
    final afterText = script.params['在此之后'] as String? ?? '';
    final beforeText = script.params['在此之前'] as String? ?? '';
    final skipWhenNotFound = script.params['未找到时跳过'] as bool? ?? true;

    if (imageSrc.isEmpty) {
      if (skipWhenNotFound) {
        return const _StepExecutionResult(
            success: true, isSkipped: true, message: '图片地址为空，已跳过');
      }
      return const _StepExecutionResult(success: false);
    }

    final imageSrcJson = jsonEncode(imageSrc);
    final afterTextJson = jsonEncode(afterText);
    final beforeTextJson = jsonEncode(beforeText);
    final navMark = 'nav_${DateTime.now().microsecondsSinceEpoch}';
    final navMarkJson = jsonEncode(navMark);

    bool stepTriggeredNav = false;
    String? stepNavMark;
    String? stepPreUrl;
    final success = await _pollUntilSuccess(() async {
      final rawResult = await controller.evaluateJavascript(source: '''
        (function() {
          $_highlightJs
          try {
            // 1. Find all images
            let images = Array.from(document.querySelectorAll('img'));
            
            // 2. Filter by keyword/src if provided
            const imageKeyword = ($imageSrcJson).toLowerCase();
            if (imageKeyword) {
              images = images.filter(img => {
                const src = (img.getAttribute('data-auok-noimg-src') || img.src || '').toLowerCase();
                const alt = (img.alt || '').toLowerCase();
                const title = (img.title || '').toLowerCase();
                return src.includes(imageKeyword) || alt.includes(imageKeyword) || title.includes(imageKeyword);
              });
            }
            
            // 3. Filter by position (After/Before)
            const afterText = ($afterTextJson).trim();
            const beforeText = ($beforeTextJson).trim();
            
            if (afterText || beforeText) {
              images = _auokFilterByPosition(images, afterText, beforeText);
            }

            if (images.length === 0) return false;

            // 4. Apply Multiple Selection Logic
            const selectionIndex = $multipleSelection;
            let targetImg = null;

            if (selectionIndex === 0) {
              // Random
              const randomIndex = Math.floor(Math.random() * images.length);
              targetImg = images[randomIndex];
            } else if (selectionIndex > 0) {
              // Positive Index (1-based)
              const index = selectionIndex - 1;
              if (index < images.length) targetImg = images[index];
            } else {
              // Negative Index (-1 means last)
              const index = images.length + selectionIndex;
              if (index >= 0) targetImg = images[index];
            }
            
            if (targetImg) {
              // 智能侦测是否触发跨页导航（如 <a> 包装的图片、表单提交按钮图片）
              const anchor = targetImg.closest('a');
              let isNav = false;
              if (anchor) {
                const href = (anchor.getAttribute('href') || '').trim();
                if (href && !href.startsWith('#') && !href.startsWith('javascript:void') && !href.startsWith('javascript:;')) {
                  isNav = true;
                }
              }
              if (!isNav) {
                const form = targetImg.closest('form');
                const isSubmit = targetImg.type === 'submit' || targetImg.getAttribute('type') === 'submit';
                if (form && isSubmit) {
                  isNav = true;
                }
              }

              const _auokNavMark = $navMarkJson;
              const _auokPreHref = location.href;
              if (_auokNavMark) window.__auok_nav_mark = _auokNavMark;
              let _auokUnloading = false;
              const _auokUnloadHandler = function() { _auokUnloading = true; };
              window.addEventListener('beforeunload', _auokUnloadHandler, { once: true });

              _auokSimulateClick(targetImg);
              // 若自身不是链接但父级为 <a> 则联动仿真触发
              if (anchor && anchor !== targetImg) {
                const anchorHref = (anchor.getAttribute('href') || '').trim();
                if (anchorHref && !anchorHref.startsWith('#') && !anchorHref.startsWith('javascript:')) {
                  _auokSimulateClick(anchor);
                }
              }
              window.removeEventListener('beforeunload', _auokUnloadHandler);
              if (_auokUnloading || location.href !== _auokPreHref) {
                isNav = true;
              }
              return JSON.stringify({ success: true, isNavTrigger: isNav, navMark: _auokNavMark, preUrl: _auokPreHref });
            }
            
            return JSON.stringify({ success: false, isNavTrigger: false });
          } catch (e) {
            console.error(e);
            return false;
          }
        })();
      ''');

      if (rawResult == null) return false;
      final rawStr = rawResult.toString().trim();
      if (rawStr == 'true') {
        return true;
      }
      try {
        final parsed = jsonDecode(rawStr);
        if (parsed is Map) {
          if (parsed['success'] == true) {
            if (parsed['isNavTrigger'] == true) {
              stepTriggeredNav = true;
            }
            if (parsed['navMark'] != null) {
              stepNavMark = parsed['navMark'].toString();
            }
            if (parsed['preUrl'] != null) {
              stepPreUrl = parsed['preUrl'].toString();
            }
            return true;
          }
        }
      } catch (_) {}
      return false;
    }, timeout: _getElementWaitTimeout(script), isCancelled: isCancelled);

    if (success) {
      return _StepExecutionResult(
        success: true,
        isNavTrigger: stepTriggeredNav,
        navMark: stepNavMark,
        preUrl: stepPreUrl,
      );
    }

    if (skipWhenNotFound) {
      final msg = '未找到图片目标 [$imageSrc]，已跳过';
      return _StepExecutionResult(
        success: true,
        isSkipped: true,
        message: msg,
      );
    } else {
      onStatusChanged?.call(ScriptStatus.failure, '未找到图片目标 [$imageSrc]', null);
      return const _StepExecutionResult(success: false);
    }
  }

  /// 统一执行逻辑脚本分支内联子脚本 (Map)
  Future<bool> _executeLogicBranchAction(
    InAppWebViewController? controller,
    dynamic branchAction, {
    required int executionDelay,
    bool fastMode = false,
    Function(ScriptStatus status, String? message, double? progress)?
        onStatusChanged,
    Future<void> Function({
      String? preNavToken,
      String? preUrl,
      int? preLoadStartEpoch,
      int? preLoadStopEpoch,
      int probeWindowMs,
    })? waitForPageLoad,
    ({bool isLoading, int startEpoch, int stopEpoch}) Function()?
        getTabLoadState,
    bool Function()? isEgretGameTab,
    VoidCallback? onEgretDetected,
    void Function(bool didExecuteAction)? onActionExecuted,
    List<Script>? scripts,
    Map<String, String>? variables,
  }) async {
    if (branchAction is Map) {
      final rawMap = Map<String, dynamic>.from(branchAction);
      final childScript = (rawMap.containsKey('params') &&
              rawMap['params'] is Map &&
              rawMap.containsKey('type'))
          ? Script.fromMap(rawMap)
          : Script.fromUserMap(rawMap);
      return await execute(
        controller,
        childScript,
        executionDelay: 0,
        fastMode: fastMode,
        waitForPageLoad: waitForPageLoad,
        getTabLoadState: getTabLoadState,
        isEgretGameTab: isEgretGameTab,
        onEgretDetected: onEgretDetected,
        onActionExecuted: onActionExecuted,
        scripts: scripts,
        variables: variables,
        onStatusChanged: (status, msg, prog) {
          if (status == ScriptStatus.jump ||
              status == ScriptStatus.replaced ||
              status == ScriptStatus.callSubroutine ||
              status == ScriptStatus.stopped ||
              status == ScriptStatus.paused ||
              status == ScriptStatus.notification) {
            onStatusChanged?.call(status, msg, prog);
          } else if (status == ScriptStatus.running ||
              status == ScriptStatus.waiting) {
            onStatusChanged?.call(
                status, '分支(${childScript.type}): ${msg ?? "执行中..."}', prog);
          } else if (status == ScriptStatus.failure) {
            onStatusChanged?.call(
                status, '分支(${childScript.type})失败: ${msg ?? ""}', prog);
          }
        },
      );
    }
    return true;
  }

  /// 解析时间对比目标时刻，支持：
  /// 1) 完整日期时间: yyyy-MM-dd HH:mm:ss (如 2013-01-01 09:30:58)
  /// 2) 仅时分秒: HH:mm:ss (默认今天)
  /// 3) 相对偏移: +HH:mm:ss (首次运行自动按当前时间累加并缓存在脚本实例中)
  DateTime? _resolveComparisonTargetTime(
    String rawTime, {
    Script? cacheOwner,
    DateTime? now,
  }) {
    final trimmed = rawTime.trim();
    if (trimmed.isEmpty) return null;
    final current = now ?? DateTime.now();

    if (trimmed.startsWith('+')) {
      final relMatch =
          RegExp(r'^\+(\d+):(\d{1,2}):(\d{1,2})$').firstMatch(trimmed);
      if (relMatch == null) return null;
      final hours = int.tryParse(relMatch.group(1)!);
      final minutes = int.tryParse(relMatch.group(2)!);
      final seconds = int.tryParse(relMatch.group(3)!);
      if (hours == null ||
          minutes == null ||
          seconds == null ||
          hours < 0 ||
          minutes < 0 ||
          minutes > 59 ||
          seconds < 0 ||
          seconds > 59) {
        return null;
      }
      if (cacheOwner != null &&
          cacheOwner.runtimeTargetTime != null &&
          cacheOwner.runtimeTargetTimeSource == trimmed) {
        return cacheOwner.runtimeTargetTime!;
      }
      final target = current.add(
          Duration(hours: hours, minutes: minutes, seconds: seconds));
      if (cacheOwner != null) {
        cacheOwner.runtimeTargetTime = target;
        cacheOwner.runtimeTargetTimeSource = trimmed;
      }
      return target;
    }

    final fullMatch = RegExp(
            r'^(\d{4})-(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{1,2}):(\d{1,2})$')
        .firstMatch(trimmed);
    if (fullMatch != null) {
      final year = int.tryParse(fullMatch.group(1)!);
      final month = int.tryParse(fullMatch.group(2)!);
      final day = int.tryParse(fullMatch.group(3)!);
      final hour = int.tryParse(fullMatch.group(4)!);
      final minute = int.tryParse(fullMatch.group(5)!);
      final second = int.tryParse(fullMatch.group(6)!);
      if (year == null ||
          month == null ||
          day == null ||
          hour == null ||
          minute == null ||
          second == null ||
          month < 1 ||
          month > 12 ||
          day < 1 ||
          day > 31 ||
          hour < 0 ||
          hour > 23 ||
          minute < 0 ||
          minute > 59 ||
          second < 0 ||
          second > 59) {
        return null;
      }
      final target = DateTime(year, month, day, hour, minute, second);
      if (target.year != year || target.month != month || target.day != day) {
        return null;
      }
      return target;
    }

    final timeOnlyMatch =
        RegExp(r'^(\d{1,2}):(\d{1,2}):(\d{1,2})$').firstMatch(trimmed);
    if (timeOnlyMatch != null) {
      final hour = int.tryParse(timeOnlyMatch.group(1)!);
      final minute = int.tryParse(timeOnlyMatch.group(2)!);
      final second = int.tryParse(timeOnlyMatch.group(3)!);
      if (hour == null ||
          minute == null ||
          second == null ||
          hour < 0 ||
          hour > 23 ||
          minute < 0 ||
          minute > 59 ||
          second < 0 ||
          second > 59) {
        return null;
      }
      return DateTime(
          current.year, current.month, current.day, hour, minute, second);
    }

    return null;
  }

  Future<bool> _executeLogicScriptAppearText(
    InAppWebViewController controller,
    Script script,
    Function(ScriptStatus status, String? message, double? progress)?
        onStatusChanged, {
    int executionDelay = 1000,
    bool fastMode = false,
    Future<void> Function({
      String? preNavToken,
      String? preUrl,
      int? preLoadStartEpoch,
      int? preLoadStopEpoch,
      int probeWindowMs,
    })? waitForPageLoad,
    ({bool isLoading, int startEpoch, int stopEpoch}) Function()?
        getTabLoadState,
    bool Function()? isEgretGameTab,
    VoidCallback? onEgretDetected,
    void Function(bool didExecuteAction)? onActionExecuted,
    List<Script>? scripts,
    Map<String, String>? variables,
  }) async {
    final appearText = script.params['出现文字'] as String? ?? '';
    final afterText = script.params['在此之后'] as String? ?? '';
    final beforeText = script.params['在此之前'] as String? ?? '';
    final trueBranch = script.params['出现时执行'];
    final falseBranch = script.params['未出现时执行'];

    if (appearText.isEmpty) return false;

    final appearTextJson = jsonEncode(appearText);
    final afterTextJson = jsonEncode(afterText);
    final beforeTextJson = jsonEncode(beforeText);

    // Check if text exists with constraints
    final result = await controller.evaluateJavascript(source: '''
      (function() {
        try {
          const targetText = ($appearTextJson).trim();
          if (!targetText) return false;
          
          const bodyHTML = document.body.innerHTML;
          const bodyText = document.body.innerText || document.body.textContent || '';
          
          const afterText = ($afterTextJson).trim();
          const beforeText = ($beforeTextJson).trim();

          // Simple check if no constraints
          if (!afterText && !beforeText) {
            return bodyText.includes(targetText);
          }
          
          let searchStartIndex = 0;
          let searchEndIndex = bodyHTML.length;
          
          if (afterText) {
            const afterIndex = bodyHTML.indexOf(afterText);
            if (afterIndex !== -1) {
              searchStartIndex = afterIndex + afterText.length;
            } else {
              return false;
            }
          }
          
          if (beforeText) {
            const beforeIndex = bodyHTML.indexOf(beforeText, searchStartIndex);
            if (beforeIndex !== -1) {
              searchEndIndex = beforeIndex;
            } else {
              return false;
            }
          }
          
          if (searchStartIndex >= searchEndIndex) return false;
          
          const searchArea = bodyHTML.substring(searchStartIndex, searchEndIndex);
          const tempDiv = document.createElement('div');
          tempDiv.innerHTML = searchArea;
          const searchAreaText = tempDiv.innerText || tempDiv.textContent || '';
          
          return searchAreaText.includes(targetText);
        } catch (e) {
          console.error(e);
          return false;
        }
      })();
    ''');

    final bool exists = result.toString() == 'true';
    final selectedBranch = exists ? trueBranch : falseBranch;
    return await _executeLogicBranchAction(
      controller,
      selectedBranch,
      executionDelay: executionDelay,
      fastMode: fastMode,
      onStatusChanged: onStatusChanged,
      waitForPageLoad: waitForPageLoad,
      getTabLoadState: getTabLoadState,
      isEgretGameTab: isEgretGameTab,
      onEgretDetected: onEgretDetected,
      onActionExecuted: onActionExecuted,
      scripts: scripts,
      variables: variables,
    );
  }

  Future<bool> _executeLogicScriptTimeComparison(
    InAppWebViewController? controller,
    Script script,
    Function(ScriptStatus status, String? message, double? progress)?
        onStatusChanged, {
    Script? cacheOwner,
    int executionDelay = 1000,
    bool fastMode = false,
    Future<void> Function({
      String? preNavToken,
      String? preUrl,
      int? preLoadStartEpoch,
      int? preLoadStopEpoch,
      int probeWindowMs,
    })? waitForPageLoad,
    ({bool isLoading, int startEpoch, int stopEpoch}) Function()?
        getTabLoadState,
    bool Function()? isEgretGameTab,
    VoidCallback? onEgretDetected,
    void Function(bool didExecuteAction)? onActionExecuted,
    List<Script>? scripts,
    Map<String, String>? variables,
  }) async {
    final targetTimeStr = (script.params['目标值'] ?? '').toString();
    final afterBranch = script.params['出现时执行'];
    final beforeBranch = script.params['未出现时执行'];

    if (targetTimeStr.trim().isEmpty) return false;

    try {
      final now = DateTime.now();
      final targetTime = _resolveComparisonTargetTime(
        targetTimeStr,
        cacheOwner: cacheOwner ?? script,
        now: now,
      );
      if (targetTime == null) {
        onStatusChanged?.call(
            ScriptStatus.failure, '时间格式错误: $targetTimeStr', null);
        return false;
      }

      final selectedBranch =
          now.isAfter(targetTime) ? afterBranch : beforeBranch;
      return await _executeLogicBranchAction(
        controller,
        selectedBranch,
        executionDelay: executionDelay,
        fastMode: fastMode,
        onStatusChanged: onStatusChanged,
        waitForPageLoad: waitForPageLoad,
        getTabLoadState: getTabLoadState,
        isEgretGameTab: isEgretGameTab,
        onEgretDetected: onEgretDetected,
        onActionExecuted: onActionExecuted,
        scripts: scripts,
        variables: variables,
      );
    } catch (e) {
      debugPrint('Time comparison error: $e');
      return false;
    }
  }

  Future<bool> _executeLogicScriptValueComparison(
    InAppWebViewController controller,
    Script script,
    Function(ScriptStatus status, String? message, double? progress)?
        onStatusChanged, {
    int executionDelay = 1000,
    bool fastMode = false,
    Future<void> Function({
      String? preNavToken,
      String? preUrl,
      int? preLoadStartEpoch,
      int? preLoadStopEpoch,
      int probeWindowMs,
    })? waitForPageLoad,
    ({bool isLoading, int startEpoch, int stopEpoch}) Function()?
        getTabLoadState,
    bool Function()? isEgretGameTab,
    VoidCallback? onEgretDetected,
    void Function(bool didExecuteAction)? onActionExecuted,
    List<Script>? scripts,
    Map<String, String>? variables,
  }) async {
    final targetValueStr = script.params['目标值'] as String? ?? '';
    final compareMethod = script.params['对比方式'] as String? ?? '>';
    final multipleSelection = script.params['多个筛选'] as int? ?? 1;
    final afterText = script.params['在此之后'] as String? ?? '';
    final beforeText = script.params['在此之前'] as String? ?? '';
    final trueBranch = script.params['出现时执行'];
    final falseBranch = script.params['未出现时执行'];

    if (targetValueStr.isEmpty) return false;
    final targetValue = double.tryParse(targetValueStr);
    if (targetValue == null) return false;

    final afterTextJson = jsonEncode(afterText);
    final beforeTextJson = jsonEncode(beforeText);

    final result = await controller.evaluateJavascript(source: '''
      (function() {
        try {
          const bodyHTML = document.body.innerHTML;
          const afterText = ($afterTextJson).trim();
          const beforeText = ($beforeTextJson).trim();
          
          let searchStartIndex = 0;
          let searchEndIndex = bodyHTML.length;
          
          if (afterText) {
            const afterIndex = bodyHTML.indexOf(afterText);
            if (afterIndex !== -1) {
              searchStartIndex = afterIndex + afterText.length;
            } else {
              return null; // After text not found
            }
          }
          
          if (beforeText) {
            const beforeIndex = bodyHTML.indexOf(beforeText, searchStartIndex);
            if (beforeIndex !== -1) {
              searchEndIndex = beforeIndex;
            } else {
              return null; // Before text not found
            }
          }
          
          if (searchStartIndex >= searchEndIndex) return null;
          
          const searchArea = bodyHTML.substring(searchStartIndex, searchEndIndex);
          
          // Extract numbers from search area
          // This regex matches integers and floats
          const regex = /[-+]?[0-9]*\\.?[0-9]+/g;
          const matches = searchArea.match(regex);
          
          if (!matches || matches.length === 0) return null;
          
          const numbers = matches.map(Number);
          
          // Apply Multiple Selection Logic
          const selectionIndex = $multipleSelection;
          let selectedValue = null;

          if (selectionIndex === 0) {
            // Random
            const randomIndex = Math.floor(Math.random() * numbers.length);
            selectedValue = numbers[randomIndex];
          } else if (selectionIndex > 0) {
            // Positive Index (1-based)
            const index = selectionIndex - 1;
            if (index < numbers.length) selectedValue = numbers[index];
          } else {
            // Negative Index (-1 means last)
            const index = numbers.length + selectionIndex;
            if (index >= 0) selectedValue = numbers[index];
          }
          
          return selectedValue;
        } catch (e) {
          console.error(e);
          return null;
        }
      })();
    ''');

    if (result == null) return false; // No number found

    final extractedValue = double.tryParse(result.toString());
    if (extractedValue == null) return false;

    bool conditionMet = false;
    switch (compareMethod) {
      case '>':
        conditionMet = extractedValue > targetValue;
        break;
      case '<':
        conditionMet = extractedValue < targetValue;
        break;
      case '=':
        conditionMet = (extractedValue - targetValue).abs() < 0.0001;
        break;
      case '>=':
        conditionMet = extractedValue >= targetValue;
        break;
      case '<=':
        conditionMet = extractedValue <= targetValue;
        break;
    }

    final selectedBranch = conditionMet ? trueBranch : falseBranch;
    return await _executeLogicBranchAction(
      controller,
      selectedBranch,
      executionDelay: executionDelay,
      fastMode: fastMode,
      onStatusChanged: onStatusChanged,
      waitForPageLoad: waitForPageLoad,
      getTabLoadState: getTabLoadState,
      isEgretGameTab: isEgretGameTab,
      onEgretDetected: onEgretDetected,
      onActionExecuted: onActionExecuted,
      scripts: scripts,
      variables: variables,
    );
  }

  Future<bool> _executeNewWindowScript(
      Script script,
      Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged) async {
    try {
      final windowName = script.params['窗口名称'] as String? ?? '';
      final windowUa = script.params['窗口UA'] as String? ?? 'Mobile';
      final rawUrl = script.params['网址'] as String? ?? 'about:blank';
      final url = _normalizeUrl(rawUrl);
      final scriptPath = script.params['脚本集'] as String?;
      final executeImmediately = script.params['立即执行'] as bool? ?? false;

      // Access BrowserProvider via global context or pass it in?
      // Since ScriptExecutor is a service, it might not have direct access to Provider.
      // However, we can use the navigator key to get the context.
      final context = BrowserProvider.navigatorKey.currentContext;
      if (context == null) {
        onStatusChanged?.call(ScriptStatus.failure, '无法获取上下文', null);
        return false;
      }

      final browserProvider =
          Provider.of<BrowserProvider>(context, listen: false);
      final scriptProvider =
          Provider.of<ScriptProvider>(context, listen: false);

      // Create new tab
      final prevCount = browserProvider.tabs.length;
      await browserProvider.addTab(
        initialUrl: url,
        customName: windowName,
        customUserAgent: windowUa,
      );

      // 获取刚刚创建的目标标签页并统一通过 importScriptToTab 解析剥离全局设置与注入配置
      if (scriptPath != null &&
          scriptPath.isNotEmpty &&
          browserProvider.tabs.length > prevCount) {
        final newTab = browserProvider.tabs.last;
        final file = File(scriptPath);
        if (await file.exists()) {
          final content = await file.readAsString();
          scriptProvider.importScriptToTab(content, newTab, scriptPath);

          if (executeImmediately) {
            // 异步轮询等待新标签页 WebView 初始化完毕，最长等待 10 秒；若标签已被关闭则中止
            () async {
              int attempts = 0;
              while (newTab.controller == null &&
                  attempts < 50 &&
                  browserProvider.tabs.contains(newTab)) {
                await Future.delayed(const Duration(milliseconds: 200));
                attempts++;
              }
              if (newTab.controller != null &&
                  browserProvider.tabs.contains(newTab)) {
                final targetIndex = browserProvider.tabs.indexOf(newTab);
                if (targetIndex != -1) {
                  scriptProvider.startExecution(
                      newTab.controller!, targetIndex, newTab);
                }
              }
            }();
          }
        }
      }

      return true;
    } catch (e) {
      debugPrint('New window script error: $e');
      return false;
    }
  }

  Future<bool> _executeJumpScript(
      Script script,
      Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged) async {
    final targetIndexStr = script.params['跳转的脚本序号']?.toString() ?? '';
    final targetIndex = int.tryParse(targetIndexStr);

    if (targetIndex != null) {
      onStatusChanged?.call(ScriptStatus.jump, targetIndex.toString(), null);
      return true;
    } else {
      onStatusChanged?.call(ScriptStatus.failure, '无效的跳转序号', null);
      return false;
    }
  }

  String _generateStringFromPattern(String pattern) {
    String result = pattern;
    final random = Random();

    // Replace [0-9]{n}
    result = result.replaceAllMapped(RegExp(r'\[0-9\]\{(\d+)\}'), (match) {
      int count = int.parse(match.group(1)!);
      String generated = '';
      for (int i = 0; i < count; i++) {
        generated += random.nextInt(10).toString();
      }
      return generated;
    });

    // Replace [a-z]{n}
    result = result.replaceAllMapped(RegExp(r'\[a-z\]\{(\d+)\}'), (match) {
      int count = int.parse(match.group(1)!);
      return _getRandomString(count, 'abcdefghijklmnopqrstuvwxyz');
    });

    // Replace [A-Z]{n}
    result = result.replaceAllMapped(RegExp(r'\[A-Z\]\{(\d+)\}'), (match) {
      int count = int.parse(match.group(1)!);
      return _getRandomString(count, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ');
    });

    // Replace [a-zA-Z]{n}
    result = result.replaceAllMapped(RegExp(r'\[a-zA-Z\]\{(\d+)\}'), (match) {
      int count = int.parse(match.group(1)!);
      return _getRandomString(
          count, 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ');
    });

    return result;
  }

  String _getRandomString(int length, String chars) {
    final random = Random();
    return String.fromCharCodes(Iterable.generate(
        length, (_) => chars.codeUnitAt(random.nextInt(chars.length))));
  }

  Future<bool> _executeScrollPage(
      InAppWebViewController controller,
      Script script,
      Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged,
      {bool Function()? isEgretGameTab}) async {
    final params = script.params;
    final direction = params['方向'] as String? ?? '向下';
    final distance = params['距离'] as int? ?? 500;
    final directionJson = jsonEncode(direction);
    final egretInclude =
        (isEgretGameTab?.call() ?? false) ? _egretCanvasProbeJs : '';

    // 智能双模滚动：普通网页直接 DOM 滚动，已识别为白鹭/Canvas 游戏的标签页才执行 Canvas 触控滑动
    final jsCode = '''
      (async function() {
        $egretInclude
        let scrolled = false;

        // 1. 若探测到白鹭 Canvas 游戏，执行真实 Canvas 多帧连续触摸手势滑动
        if (typeof _auokGetEgretContext === 'function' && typeof _auokSimulateCanvasSwipe === 'function') {
          const ctx = _auokGetEgretContext();
          if (ctx && ctx.canvas) {
            try {
              await _auokSimulateCanvasSwipe(ctx.canvas, $directionJson, $distance, 350);
              scrolled = true;
            } catch(_) {}
          }
        }

        // 2. 同时执行常规网页窗口 DOM 级滚动
        try {
          const dir = $directionJson;
          const dist = $distance;
          switch (dir) {
            case '向上':
              window.scrollBy({ top: -dist, behavior: 'smooth' });
              break;
            case '向下':
              window.scrollBy({ top: dist, behavior: 'smooth' });
              break;
            case '到顶':
              window.scrollTo({ top: 0, behavior: 'smooth' });
              break;
            case '到底':
              window.scrollTo({ top: document.body.scrollHeight, behavior: 'smooth' });
              break;
            default:
              window.scrollBy({ top: dist, behavior: 'smooth' });
          }
          scrolled = true;
        } catch(_) {}

        return scrolled;
      })();
    ''';

    try {
      final result = await controller.evaluateJavascript(source: jsCode);
      onStatusChanged?.call(ScriptStatus.success, '已执行滑动: $direction ($distance px)', null);
      return result.toString() == 'true';
    } catch (e) {
      debugPrint('Scroll error: $e');
      onStatusChanged?.call(ScriptStatus.failure, '滑动页面异常: $e', null);
      return false;
    }
  }

  Future<bool> _executeWaitForText(
      InAppWebViewController controller,
      Script script,
      Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged,
      {bool Function()? isEgretGameTab,
      bool Function()? isCancelled}) async {
    final params = script.params;
    final targetText = params['出现文字'] as String? ?? '';
    final timeoutDuration = _getStepTimeout(script, defaultMs: 10000);

    if (targetText.isEmpty) {
      onStatusChanged?.call(ScriptStatus.failure, '未指定等待文字', null);
      return false;
    }

    final targetTextJson = jsonEncode(targetText);
    final totalMs = timeoutDuration.inMilliseconds;
    final timeoutSeconds = (totalMs / 1000).ceil();
    final stopwatch = Stopwatch()..start();
    int lastReportSec = -1;
    final egretInclude =
        (isEgretGameTab?.call() ?? false) ? _egretCanvasProbeJs : '';

    final jsCode = '''
      (function() {
        $egretInclude
        try {
          const bodyText = document.body.innerText || document.body.textContent || '';
          if (bodyText.includes($targetTextJson)) return true;
          if (typeof _auokGetEgretContext === 'function' && typeof _auokScanEgretNodes === 'function') {
            const ctx = _auokGetEgretContext();
            if (ctx) {
              const egretNodes = _auokScanEgretNodes(ctx.stage);
              if (egretNodes && egretNodes.some(n => n.text && n.text.includes($targetTextJson))) {
                return true;
              }
            }
          }
          return false;
        } catch(e) {
          return false;
        }
      })();
    ''';

    while (stopwatch.elapsedMilliseconds < totalMs) {
      if (isCancelled?.call() ?? false) return false;
      final elapsedSec = stopwatch.elapsedMilliseconds ~/ 1000;
      if (elapsedSec != lastReportSec) {
        lastReportSec = elapsedSec;
        double progress = (stopwatch.elapsedMilliseconds / totalMs).clamp(0.0, 1.0);
        onStatusChanged?.call(ScriptStatus.waiting, '等待文字 "$targetText" ($elapsedSec/${timeoutSeconds}s)...', progress);
      }

      try {
        final result = await controller.evaluateJavascript(source: jsCode);
        if (result.toString() == 'true') {
          onStatusChanged?.call(ScriptStatus.success, '文字已出现', 1.0);
          return true;
        }
      } catch (_) {}

      if (isCancelled?.call() ?? false) return false;
      // 极速微轮询：前 500ms 每 40ms 检测一次，之后每 120ms 检测一次，文字就绪毫秒级秒过
      final delay = stopwatch.elapsedMilliseconds < 500 ? 40 : 120;
      await Future.delayed(Duration(milliseconds: delay));
    }

    onStatusChanged?.call(ScriptStatus.failure, '等待超时，文字未出现', null);
    return false;
  }

  /// 对提取到的文本应用正则预处理（pattern 为空则原样返回）
  /// 返回 `(value, matched)`；当 pattern 语法非法时抛出 [FormatException]
  static ({String value, bool matched}) applyExtractRegex(
      String rawText, String pattern) {
    final trimmedPattern = pattern.trim();
    if (trimmedPattern.isEmpty) {
      return (value: rawText, matched: true);
    }
    final regExp = RegExp(trimmedPattern, multiLine: true);
    final match = regExp.firstMatch(rawText);
    if (match == null) {
      return (value: '', matched: false);
    }
    if (match.groupCount > 0) {
      for (int i = 1; i <= match.groupCount; i++) {
        final g = match.group(i);
        if (g != null) {
          return (value: g, matched: true);
        }
      }
    }
    return (value: match.group(0) ?? '', matched: true);
  }

  /// 在整页文本中按「在此之后 / 在此之前」截取目标片段，支持多个匹配筛选（1: 第1个，-1: 最后一个，0: 随机）
  static String? extractBetweenText(
    String rawBodyText, {
    required String afterText,
    required String beforeText,
    int multipleSelection = 1,
  }) {
    if (afterText.isEmpty && beforeText.isEmpty) {
      return null;
    }
    final normalized =
        rawBodyText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final matches = <String>[];
    int searchStart = 0;

    if (afterText.isNotEmpty && beforeText.isNotEmpty) {
      while (searchStart < normalized.length) {
        final afterIdx = normalized.indexOf(afterText, searchStart);
        if (afterIdx == -1) break;
        final contentStart = afterIdx + afterText.length;
        final beforeIdx = normalized.indexOf(beforeText, contentStart);
        if (beforeIdx == -1) break;
        matches.add(normalized.substring(contentStart, beforeIdx).trim());
        searchStart = beforeIdx + beforeText.length;
      }
    } else if (afterText.isNotEmpty) {
      while (searchStart < normalized.length) {
        final afterIdx = normalized.indexOf(afterText, searchStart);
        if (afterIdx == -1) break;
        final contentStart = afterIdx + afterText.length;
        final nlIdx = normalized.indexOf('\n', contentStart);
        final contentEnd = nlIdx == -1 ? normalized.length : nlIdx;
        matches.add(normalized.substring(contentStart, contentEnd).trim());
        searchStart =
            nlIdx == -1 ? normalized.length : contentEnd + 1;
      }
    } else {
      while (searchStart < normalized.length) {
        final beforeIdx = normalized.indexOf(beforeText, searchStart);
        if (beforeIdx == -1) break;
        final lineStart = beforeIdx == 0
            ? 0
            : (normalized.lastIndexOf('\n', beforeIdx - 1) + 1);
        matches.add(normalized.substring(lineStart, beforeIdx).trim());
        searchStart = beforeIdx + beforeText.length;
      }
    }

    if (matches.isEmpty) return null;
    if (multipleSelection == 0) {
      return matches[Random().nextInt(matches.length)];
    }
    if (multipleSelection > 0) {
      final idx = multipleSelection - 1;
      return idx < matches.length ? matches[idx] : null;
    }
    final idx = matches.length + multipleSelection;
    return idx >= 0 && idx < matches.length ? matches[idx] : null;
  }

  Future<bool> _executeExtractText(
      InAppWebViewController controller,
      Script script,
      Function(ScriptStatus status, String? message, double? progress)?
          onStatusChanged,
      {Map<String, String>? variables,
      bool Function()? isCancelled}) async {
    final params = script.params;
    final extractMode = (params['提取方式'] as String? ?? '元素选择器').trim();
    final regexPattern = (params['正则预处理'] as String? ?? '').trim();

    // 提前校验正则语法，避免耗时轮询后才暴露语法错误
    if (regexPattern.isNotEmpty) {
      try {
        RegExp(regexPattern, multiLine: true);
      } on FormatException catch (e) {
        onStatusChanged?.call(
            ScriptStatus.failure, '正则预处理语法错误: ${e.message}', null);
        return false;
      }
    }

    final timeout = _getStepTimeout(script);
    String? extractedValue;
    bool success = false;

    if (extractMode == '前后文截取') {
      final afterText = (params['在此之后'] as String? ?? '');
      final beforeText = (params['在此之前'] as String? ?? '');
      final multipleSelection =
          int.tryParse((params['多个筛选'] ?? 1).toString()) ?? 1;

      if (afterText.isEmpty && beforeText.isEmpty) {
        onStatusChanged?.call(
            ScriptStatus.failure, '请至少填写「在...之后」或「在...之前」', null);
        return false;
      }

      const bodyTextJs = '''
        (function() {
          try {
            if (!document.body) return null;
            return document.body.innerText || document.body.textContent || '';
          } catch(e) {
            return null;
          }
        })();
      ''';

      success = await _pollUntilSuccess(() async {
        try {
          final result = await controller.evaluateJavascript(source: bodyTextJs);
          if (result == null) return false;
          final matched = extractBetweenText(
            result.toString(),
            afterText: afterText,
            beforeText: beforeText,
            multipleSelection: multipleSelection,
          );
          if (matched != null) {
            extractedValue = matched;
            return true;
          }
          return false;
        } catch (_) {
          return false;
        }
      }, timeout: timeout, isCancelled: isCancelled);
    } else {
      final selector = params['CSS选择器'] as String? ?? '';
      final attribute =
          params['属性'] as String? ?? 'text'; // 'text', 'html', or attribute name

      if (selector.isEmpty) {
        onStatusChanged?.call(ScriptStatus.failure, '未指定CSS选择器', null);
        return false;
      }

      final selectorJson = jsonEncode(selector);
      final attributeJson = jsonEncode(attribute);

      final jsCode = '''
        (function() {
          try {
            const el = document.querySelector($selectorJson);
            if (!el) return null;
            
            const attr = $attributeJson;
            if (attr === "text") {
              return el.innerText || el.textContent;
            } else if (attr === "html") {
              return el.innerHTML;
            } else if (attr === "value" && "value" in el) {
              return el.value;
            } else {
              return el.getAttribute(attr);
            }
          } catch(e) {
            return null;
          }
        })();
      ''';

      // 智能微轮询：支持在异步组件渲染期间持续探测，提取到内容瞬间立即返回
      success = await _pollUntilSuccess(() async {
        try {
          final result = await controller.evaluateJavascript(source: jsCode);
          if (result != null) {
            extractedValue = result.toString();
            return true;
          }
          return false;
        } catch (_) {
          return false;
        }
      }, timeout: timeout, isCancelled: isCancelled);
    }

    if (success && extractedValue != null) {
      String finalValue = extractedValue!;
      bool regexMatched = true;
      if (regexPattern.isNotEmpty) {
        try {
          final processed = applyExtractRegex(finalValue, regexPattern);
          finalValue = processed.value;
          regexMatched = processed.matched;
        } on FormatException catch (e) {
          onStatusChanged?.call(
              ScriptStatus.failure, '正则预处理语法错误: ${e.message}', null);
          return false;
        }
      }

      final varName = params['变量名'] as String? ?? '';
      final suffix = (!regexMatched && regexPattern.isNotEmpty) ? ' (正则未匹配)' : '';
      if (varName.isNotEmpty && variables != null) {
        variables[varName] = finalValue;
        onStatusChanged?.call(
            ScriptStatus.notification, '提取成功: \$$varName = $finalValue$suffix', null);
      } else {
        onStatusChanged?.call(
            ScriptStatus.notification, '提取结果: $finalValue$suffix', null);
      }
      return true;
    } else {
      onStatusChanged?.call(
        ScriptStatus.failure,
        extractMode == '前后文截取' ? '未找到匹配的前后文内容' : '未找到元素或属性为空',
        null,
      );
      return false;
    }
  }

  /// 对数字表达式执行安全四则运算（支持 + - * / % 括号及一元正负号）
  static double evaluateMathExpression(String expression) {
    return _MathExprParser(expression).parse();
  }

  /// 对变量执行数学计算、正则提取/替换或字符串拼接/截取，返回执行结果与提示
  static ({bool success, String value, String message}) computeVariableOperation({
    required String operationMode,
    required String inputText,
    String pattern = '',
    String replacement = '',
    int decimals = -1,
  }) {
    try {
      if (operationMode == '四则运算') {
        final raw = evaluateMathExpression(inputText);
        final String formatted;
        if (decimals >= 0) {
          formatted = raw.toStringAsFixed(decimals);
        } else if (raw == raw.roundToDouble() && raw.abs() < 1e15) {
          formatted = raw.toInt().toString();
        } else {
          formatted = raw
              .toStringAsFixed(6)
              .replaceFirst(RegExp(r'0+$'), '')
              .replaceFirst(RegExp(r'\.$'), '');
        }
        return (success: true, value: formatted, message: formatted);
      } else if (operationMode == '正则提取') {
        if (pattern.isEmpty) {
          return (success: false, value: inputText, message: '正则表达式不能为空');
        }
        final extracted = applyExtractRegex(inputText, pattern);
        return (
          success: true,
          value: extracted.value,
          message: extracted.matched ? extracted.value : '正则未匹配，保留原值',
        );
      } else if (operationMode == '正则替换') {
        if (pattern.isEmpty) {
          return (success: false, value: inputText, message: '正则表达式不能为空');
        }
        final reg = RegExp(pattern, multiLine: true);
        final replaced = inputText.replaceAll(reg, replacement);
        return (success: true, value: replaced, message: replaced);
      } else {
        // 默认：字符串拼接/直接赋值
        return (success: true, value: inputText, message: inputText);
      }
    } on FormatException catch (e) {
      return (success: false, value: '', message: '计算失败: ${e.message}');
    } catch (e) {
      return (success: false, value: '', message: '计算失败: $e');
    }
  }

  bool _executeVariableOperation(
    Script script,
    Function(ScriptStatus status, String? message, double? progress)?
        onStatusChanged, {
    Map<String, String>? variables,
  }) {
    final params = script.params;
    final targetVar = (params['目标变量'] ?? params['变量名'] ?? '').toString().trim();
    if (targetVar.isEmpty) {
      onStatusChanged?.call(ScriptStatus.failure, '请填写目标变量名', null);
      return false;
    }
    final mode = (params['运算方式'] ?? '四则运算').toString().trim();
    final inputExpr = (params['表达式'] ?? '').toString();
    final pattern = (params['正则'] ?? '').toString();
    final replacement = (params['替换文本'] ?? '').toString();
    final decimals = int.tryParse((params['保留小数'] ?? '-1').toString()) ?? -1;

    final outcome = computeVariableOperation(
      operationMode: mode,
      inputText: inputExpr,
      pattern: pattern,
      replacement: replacement,
      decimals: decimals,
    );
    if (!outcome.success) {
      onStatusChanged?.call(ScriptStatus.failure, outcome.message, null);
      return false;
    }

    if (variables != null) {
      variables[targetVar] = outcome.value;
    }
    onStatusChanged?.call(
      ScriptStatus.notification,
      '变量计算: \$$targetVar = ${outcome.value}',
      null,
    );
    return true;
  }

  /// 递归解析脚本参数中的动态变量引用（将 ${varName} 替换为对应值）
  Script _resolveVariables(Script original, Map<String, String>? vars) {
    if (vars == null || vars.isEmpty) return original;
    final newParams = <String, dynamic>{};
    original.params.forEach((key, value) {
      newParams[key] = _replaceVarInValue(value, vars);
    });
    return Script(
      type: original.type,
      params: newParams,
      isEnabled: original.isEnabled,
      status: original.status,
      statusMessage: original.statusMessage,
      progress: original.progress,
    );
  }

  dynamic _replaceVarInValue(dynamic val, Map<String, String> vars) {
    if (val is String) {
      String str = val;
      vars.forEach((k, v) {
        str = str.replaceAll('\${$k}', v).replaceAll('\$$k', v);
      });
      return str;
    } else if (val is Map) {
      return val.map<String, dynamic>(
          (k, v) => MapEntry(k.toString(), _replaceVarInValue(v, vars)));
    } else if (val is List) {
      return val.map((e) => _replaceVarInValue(e, vars)).toList();
    }
    return val;
  }

  @visibleForTesting
  String buildClickScriptLogic(Map<String, dynamic> params, {String? navMark}) =>
      _buildClickScriptLogic(params, navMark: navMark);

  @visibleForTesting
  Duration getElementWaitTimeout(Script script) =>
      _getElementWaitTimeout(script);

  @visibleForTesting
  Script resolveVariables(Script original, Map<String, String>? vars) =>
      _resolveVariables(original, vars);

  @visibleForTesting
  DateTime? resolveComparisonTargetTime(
    String rawTime, {
    Script? cacheOwner,
    DateTime? now,
  }) =>
      _resolveComparisonTargetTime(
        rawTime,
        cacheOwner: cacheOwner,
        now: now,
      );
}

class _MathExprParser {
  final String cleaned;
  int pos = 0;

  _MathExprParser(String expression)
      : cleaned = expression.replaceAll(RegExp(r'\s+'), '');

  double parse() {
    if (cleaned.isEmpty) {
      throw const FormatException('运算表达式不能为空');
    }
    final result = _parseExpression();
    if (pos != cleaned.length) {
      throw FormatException('意外的多余字符 "${cleaned.substring(pos)}"');
    }
    return result;
  }

  double _parseExpression() {
    double value = _parseTerm();
    while (pos < cleaned.length) {
      final ch = cleaned[pos];
      if (ch == '+') {
        pos++;
        value += _parseTerm();
      } else if (ch == '-') {
        pos++;
        value -= _parseTerm();
      } else {
        break;
      }
    }
    return value;
  }

  double _parseTerm() {
    double value = _parseFactor();
    while (pos < cleaned.length) {
      final ch = cleaned[pos];
      if (ch == '*') {
        pos++;
        value *= _parseFactor();
      } else if (ch == '/') {
        pos++;
        final divisor = _parseFactor();
        if (divisor == 0) {
          throw const FormatException('除数不能为 0');
        }
        value /= divisor;
      } else if (ch == '%') {
        pos++;
        final mod = _parseFactor();
        if (mod == 0) {
          throw const FormatException('取模除数不能为 0');
        }
        value %= mod;
      } else {
        break;
      }
    }
    return value;
  }

  double _parseFactor() {
    if (pos >= cleaned.length) {
      throw const FormatException('表达式不完整');
    }
    if (cleaned[pos] == '+') {
      pos++;
      return _parseFactor();
    }
    if (cleaned[pos] == '-') {
      pos++;
      return -_parseFactor();
    }
    if (cleaned[pos] == '(') {
      pos++;
      final val = _parseExpression();
      if (pos >= cleaned.length || cleaned[pos] != ')') {
        throw const FormatException('缺少右括号 )');
      }
      pos++;
      return val;
    }
    final start = pos;
    bool seenDot = false;
    while (pos < cleaned.length) {
      final code = cleaned.codeUnitAt(pos);
      final isDigit = code >= 48 && code <= 57;
      if (isDigit) {
        pos++;
      } else if (cleaned[pos] == '.' && !seenDot) {
        seenDot = true;
        pos++;
      } else {
        break;
      }
    }
    if (pos == start) {
      throw FormatException('无效字符 "${cleaned[pos]}"');
    }
    return double.parse(cleaned.substring(start, pos));
  }
}
