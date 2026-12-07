import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show FilteringTextInputFormatter, rootBundle;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' show WebUri;
import 'package:provider/provider.dart';
import '../providers/script_provider.dart';
import '../providers/browser_provider.dart';
import '../models/script.dart';
import 'add_script_dialog.dart';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path/path.dart' as path;
import '../utils/file_manager.dart';

class RightScriptPanel extends StatelessWidget {
  final VoidCallback onAddScript;
  final VoidCallback onGlobalSettings;
  final VoidCallback onExecute;
  final VoidCallback onLoad;
  final VoidCallback? onRecordScript; // Optional callback for recording
  final VoidCallback? onPickElement; // Optional callback for DOM picker

  const RightScriptPanel({
    super.key,
    required this.onAddScript,
    required this.onGlobalSettings,
    required this.onExecute,
    required this.onLoad,
    this.onRecordScript,
    this.onPickElement,
  });

  /// 脚本运行或暂停期间禁止修改列表与运行参数，避免索引错位或循环状态分裂
  bool _guardNotExecuting(BuildContext context, ScriptProvider scriptProvider) {
    if (!scriptProvider.isExecuting) return true;
    final message = scriptProvider.isPaused
        ? '脚本已暂停，请先点击「停止」后再修改脚本或设置'
        : '脚本正在运行中，请先停止后再修改脚本或设置';
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 2),
        ),
      );
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final scriptProvider = context.watch<ScriptProvider>();

    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62), // 半透明暗黑背景，清晰透视底层网页内容，方便查看与复制
        borderRadius: const BorderRadius.horizontal(left: Radius.circular(12)),
        border: Border.all(color: Colors.white24, width: 0.8),
      ),
      child: ClipRRect(
        borderRadius: const BorderRadius.horizontal(left: Radius.circular(11.5)),
        child: Column(
          children: [
          // --- Top Section: Global Settings ---
          InkWell(
            onTap: () {
              if (_guardNotExecuting(context, scriptProvider)) {
                onGlobalSettings();
              }
            },
            child: Container(
              constraints: const BoxConstraints(minHeight: 44),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 6),
              alignment: Alignment.center,
              // 居中展示内容块，内部「执行延迟」与「循环次数」左对齐
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        '执行延迟: ',
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 10.5,
                        ),
                      ),
                      Text(
                        '${scriptProvider.executionDelay ~/ scriptProvider.delayTimeUnit.multiplier}${scriptProvider.delayTimeUnit.label}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        '循环次数: ',
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 10.5,
                        ),
                      ),
                      Text(
                        (scriptProvider.isExecuting || scriptProvider.isPaused)
                            ? scriptProvider.completedLoopProgressText
                            : '${scriptProvider.originalLoopCount}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          // 分割线：全局与中间内容分隔
          const Divider(height: 1, color: Colors.white24),

          // --- 运行模式展示条 (点击可打开全局设置切换极速/稳定) ---
          InkWell(
            onTap: () {
              if (_guardNotExecuting(context, scriptProvider)) {
                onGlobalSettings();
              }
            },
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 10),
              color: Colors.white.withValues(alpha: 0.04),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Text(
                    '模式: ',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 10.5,
                    ),
                  ),
                  Text(
                    scriptProvider.executionMode,
                    style: TextStyle(
                      color: scriptProvider.isFastMode
                          ? Colors.lightGreenAccent
                          : Colors.lightBlueAccent,
                      fontSize: 10.5,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const Divider(height: 1, color: Colors.white12),

          // --- 脚本文件名展示条 (当脚本已载入或已保存为文件时展示) ---
          if (scriptProvider.currentScriptFilePath != null &&
              scriptProvider.currentScriptFilePath!.isNotEmpty) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 10),
              color: Colors.white.withValues(alpha: 0.08),
              child: Row(
                children: [
                  const Icon(
                    Icons.description_outlined,
                    size: 14,
                    color: Colors.amberAccent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      path.basename(scriptProvider.currentScriptFilePath!),
                      style: const TextStyle(
                        color: Colors.amberAccent,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '${scriptProvider.scripts.length}',
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Colors.white12),
          ],

          // --- Middle Section: Script List & Management ---
          Expanded(
            child: Column(
              children: [
                // Header
                Container(
                  width: double.infinity,
                  padding:
                      const EdgeInsets.symmetric(vertical: 7, horizontal: 12),
                  color: Colors.white.withValues(alpha: 0.04),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '脚本列表 (${scriptProvider.scripts.length})',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),

                // Divider (Subtle)
                const Divider(height: 1, color: Colors.white12),

                // Scrollable List
                Expanded(
                  child: scriptProvider.scripts.isEmpty
                      ? _buildEmptyState(scriptProvider)
                      : ListView.builder(
                          itemCount: scriptProvider.scripts.length,
                          itemBuilder: (context, index) =>
                              _buildScriptItem(context, scriptProvider, index),
                        ),
                ),

                // Divider (Subtle)
                const Divider(height: 1, color: Colors.white12),

                // Add Script & Picker Row
                Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        onTap: () {
                          if (_guardNotExecuting(context, scriptProvider)) {
                            onAddScript();
                          }
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                scriptProvider.isExecuting
                                    ? Icons.lock_outline
                                    : Icons.add_circle_outline,
                                color: scriptProvider.isExecuting
                                    ? Colors.white54
                                    : Colors.white,
                                size: 18,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '添加脚本',
                                style: TextStyle(
                                  color: scriptProvider.isExecuting
                                      ? Colors.white54
                                      : Colors.white,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (onPickElement != null)
                      Tooltip(
                        message: '网页元素拾取器',
                        child: InkWell(
                          onTap: () {
                            if (_guardNotExecuting(context, scriptProvider)) {
                              onPickElement!();
                            }
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 12),
                            decoration: const BoxDecoration(
                              border: Border(
                                left: BorderSide(color: Colors.white12),
                              ),
                            ),
                            child: Icon(
                              Icons.my_location_rounded,
                              size: 16,
                              color: scriptProvider.isExecuting
                                  ? Colors.white38
                                  : Colors.lightBlueAccent,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),

          // Divider 2 (White) - Separates Middle and Bottom
          Container(height: 1, color: Colors.white),

          // --- Bottom Section: Action Buttons ---
          IntrinsicHeight(
            child: scriptProvider.isExecuting
                ? _buildExecutingActions(scriptProvider)
                : _buildIdleActions(context, scriptProvider),
          ),
        ],
      ),
    ),
  );
  }

  Widget _buildEmptyState(ScriptProvider scriptProvider) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Text(
            '暂无脚本',
            style: TextStyle(color: Colors.white54, fontSize: 11),
          ),
          const SizedBox(height: 8),
          InkWell(
            onTap: () {
              if (!scriptProvider.isExecuting) {
                onRecordScript?.call();
              }
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white54),
                borderRadius: BorderRadius.circular(4),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.fiber_manual_record, color: Colors.red, size: 12),
                  SizedBox(width: 4),
                  Text(
                    '录制脚本',
                    style: TextStyle(color: Colors.white, fontSize: 11),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 提取脚本的结构化属性键值对（参考原版设计，丰富展现复杂脚本详细信息）
  List<MapEntry<String, String>> _extractScriptDetails(Script script) {
    final List<MapEntry<String, String>> list = [];
    final params = script.params;
    final handledKeys = <String>{'脚本类型'};

    // 1. 脚本类型永远排在第一行
    list.add(MapEntry('脚本类型', script.type));

    // 2. 根据脚本类型或具体参数填充详细字段
    switch (script.type) {
      case '新建窗口并执行脚本':
        final boundScript = params['绑定脚本'] ?? params['脚本集'] ?? script.targetScriptPath;
        if (boundScript != null && boundScript.toString().isNotEmpty) {
          list.add(MapEntry('绑定脚本', path.basename(boundScript.toString())));
          handledKeys.addAll(['绑定脚本', '脚本集']);
        }
        if (params['窗口名称'] != null && params['窗口名称'].toString().isNotEmpty) {
          list.add(MapEntry('窗口名称', params['窗口名称'].toString()));
          handledKeys.add('窗口名称');
        }
        handledKeys.add('窗口UA');
        if (params['窗口UA'] != null &&
            params['窗口UA'].toString().isNotEmpty &&
            params['窗口UA'].toString() != 'Mobile') {
          list.add(MapEntry('窗口UA', params['窗口UA'].toString()));
        }
        final url = params['进入网址'] ?? params['网址'];
        if (url != null && url.toString().isNotEmpty) {
          list.add(MapEntry('进入网址', url.toString()));
          handledKeys.addAll(['进入网址', '网址']);
        }
        if (params.containsKey('立即执行')) {
          final execNow = params['立即执行'];
          list.add(MapEntry('立即执行', (execNow == true || execNow == '是') ? '是' : '否'));
          handledKeys.add('立即执行');
        }
        break;

      case '新建标签页并执行脚本':
        final url = params['进入网址'] ?? params['网址'];
        if (url != null && url.toString().isNotEmpty) {
          list.add(MapEntry('进入网址', url.toString()));
          handledKeys.addAll(['进入网址', '网址']);
        }
        break;

      case '点击文字':
        handledKeys.add('出现文字');
        if (params['出现文字'] != null && params['出现文字'].toString().trim().isNotEmpty) {
          list.add(MapEntry('出现文字', params['出现文字'].toString()));
        }
        final clickText = params['点击文本'] ?? params['文本'];
        if (clickText != null && clickText.toString().trim().isNotEmpty) {
          list.add(MapEntry('点击文本', clickText.toString()));
          handledKeys.addAll(['点击文本', '文本']);
        } else {
          list.add(const MapEntry('点击文本', '(留空: 匹配所有链接)'));
          handledKeys.addAll(['点击文本', '文本']);
        }
        handledKeys.add('多个筛选');
        if (params['多个筛选'] != null && params['多个筛选'] != 1) {
          final filter = params['多个筛选'];
          String filterStr = '第1个';
          if (filter == 0) {
            filterStr = '随机';
          } else if (filter is num && filter < 0) {
            filterStr = '倒数第${-filter}个';
          } else if (filter != null) {
            filterStr = '第$filter个';
          }
          list.add(MapEntry('多个筛选', filterStr));
          handledKeys.add('多个筛选');
        }
        final after = params['在...之后搜索'] ?? params['在此之后'];
        if (after != null && after.toString().isNotEmpty) {
          list.add(MapEntry('在后搜索', after.toString()));
          handledKeys.addAll(['在...之后搜索', '在此之后']);
        }
        final before = params['在...之前搜索'] ?? params['在此之前'];
        if (before != null && before.toString().isNotEmpty) {
          list.add(MapEntry('在前搜索', before.toString()));
          handledKeys.addAll(['在...之前搜索', '在此之前']);
        }
        handledKeys.add('完全匹配');
        if (params['完全匹配'] == true) {
          list.add(const MapEntry('完全匹配', '是'));
          handledKeys.add('完全匹配');
        }
        break;

      case '点击图片':
        final img = params['图片地址'] ?? params['图片特征'] ?? params['图片关键词/地址'] ?? params['点击文本'];
        handledKeys.addAll(['图片地址', '图片特征', '图片关键词/地址', '点击文本', '在此之后', '在此之前', '在...之后搜索', '在...之前搜索']);
        if (img != null && img.toString().isNotEmpty) {
          list.add(MapEntry('图片特征', img.toString()));
        }
        final imgAfter = params['在...之后搜索'] ?? params['在此之后'];
        if (imgAfter != null && imgAfter.toString().isNotEmpty) {
          list.add(MapEntry('在后搜索', imgAfter.toString()));
        }
        final imgBefore = params['在...之前搜索'] ?? params['在此之前'];
        if (imgBefore != null && imgBefore.toString().isNotEmpty) {
          list.add(MapEntry('在前搜索', imgBefore.toString()));
        }
        if (img != null && img.toString().isNotEmpty) {
          handledKeys.add('图片特征');
          handledKeys.addAll(['图片特征', '图片关键词/地址', '点击文本']);
        }
        handledKeys.add('多个筛选');
        if (params['多个筛选'] != null && params['多个筛选'] != 1) {
          final filter = params['多个筛选'];
          String filterStr = '第1个';
          if (filter == 0) {
            filterStr = '随机';
          } else if (filter is num && filter < 0) {
            filterStr = '倒数第${-filter}个';
          } else if (filter != null) {
            filterStr = '第$filter个';
          }
          list.add(MapEntry('多个筛选', filterStr));
          handledKeys.add('多个筛选');
        }
        break;

      case '输入框提交':
        handledKeys.add('多个筛选');
        final submitFilter = params['多个筛选'];
        if (submitFilter != null && submitFilter != 1) {
          String filterStr = '第$submitFilter个';
          if (submitFilter == 0) {
            filterStr = '随机';
          } else if (submitFilter is num && submitFilter < 0) {
            filterStr = '倒数第${-submitFilter}个';
          }
          list.add(MapEntry('多个筛选', filterStr));
        }
        final btnText = params['提交按钮文字'] ?? params['提交按钮'];
        if (btnText != null && btnText.toString().isNotEmpty) {
          list.add(MapEntry('提交按钮', btnText.toString()));
          handledKeys.addAll(['提交按钮文字', '提交按钮']);
        }
        final formData = params['表单数据'];
        if (formData is Map && formData.isNotEmpty) {
          final summary = formData.entries.map((e) => '${e.key}: ${e.value}').join(', ');
          list.add(MapEntry('表单数据', summary));
          handledKeys.add('表单数据');
        }
        if (params['启用正则'] == true) {
          list.add(const MapEntry('正则匹配', '是'));
          handledKeys.add('启用正则');
        }
        if (params['输入空以当前值提交'] == true) {
          list.add(const MapEntry('输入空以当前值提交', '是'));
          handledKeys.add('输入空以当前值提交');
        }
        break;

      case '进入网址':
        final url = params['进入网址'] ?? params['网址'];
        if (url != null && url.toString().isNotEmpty) {
          list.add(MapEntry('进入网址', url.toString()));
          handledKeys.addAll(['进入网址', '网址']);
        }
        break;

      case '自定义JS':
        final jsPath = params['jsFilePath']?.toString();
        if (jsPath != null && jsPath.isNotEmpty) {
          list.add(MapEntry('关联文件', path.basename(jsPath)));
          handledKeys.add('jsFilePath');
        } else {
          final code = (params['代码'] ?? params['js内容'] ?? '').toString().trim();
          if (code.isNotEmpty) {
            final firstLine = code.split('\n').first.trim();
            list.add(MapEntry('代码内容', firstLine.length > 30 ? '${firstLine.substring(0, 30)}...' : firstLine));
          }
        }
        handledKeys.addAll(['代码', 'js内容']);
        break;

      case '间隔时间':
        final h = params['时间间隔-小时'] ?? 0;
        final m = params['时间间隔-分钟'] ?? 0;
        final s = params['时间间隔-秒'] ?? 0;
        list.add(MapEntry('等待时间', '$h时$m分$s秒'));
        handledKeys.addAll(['时间间隔-小时', '时间间隔-分钟', '时间间隔-秒']);
        final target = params['间隔时间后执行脚本'] ?? script.targetScriptPath;
        if (target != null && target.toString().isNotEmpty) {
          list.add(MapEntry('后续执行', path.basename(target.toString())));
          handledKeys.add('间隔时间后执行脚本');
        }
        break;

      case '跳转脚本':
        final targetIdx = params['跳转的脚本序号'] ?? params['跳转至序号'] ?? params['跳转标签'];
        if (targetIdx != null && targetIdx.toString().isNotEmpty) {
          list.add(MapEntry('跳转序号', targetIdx.toString()));
          handledKeys.addAll(['跳转的脚本序号', '跳转至序号', '跳转标签']);
        }
        break;

      case '延时脚本':
        final delay = params['延时时间'] ?? params['执行延迟'];
        if (delay != null) {
          list.add(MapEntry('延时时长', '${delay}ms'));
          handledKeys.addAll(['延时时间', '执行延迟']);
        }
        break;

      case '逻辑脚本-出现文字':
        final txt = params['出现文字'] ?? params['检测文字'];
        if (txt != null && txt.toString().isNotEmpty) {
          list.add(MapEntry('出现文字', txt.toString()));
          handledKeys.addAll(['出现文字', '检测文字']);
        }
        handledKeys.addAll(['在...之后搜索', '在此之后', '在...之前搜索', '在此之前']);
        final appearAfter = params['在...之后搜索'] ?? params['在此之后'];
        if (appearAfter != null && appearAfter.toString().isNotEmpty) {
          list.add(MapEntry('在后搜索', appearAfter.toString()));
        }
        final appearBefore = params['在...之前搜索'] ?? params['在此之前'];
        if (appearBefore != null && appearBefore.toString().isNotEmpty) {
          list.add(MapEntry('在前搜索', appearBefore.toString()));
        }
        final trueSummary =
            _formatBranchActionSummary(params['出现时执行']);
        if (trueSummary != null) {
          list.add(MapEntry('满足执行', trueSummary));
        }
        handledKeys.addAll(['出现时执行', '满足执行']);
        final falseSummary =
            _formatBranchActionSummary(params['未出现时执行']);
        if (falseSummary != null) {
          list.add(MapEntry('未出现执行', falseSummary));
        }
        handledKeys.addAll(['未出现时执行', '不满足执行']);
        break;

      case '逻辑脚本-时间对比':
        final targetVal =
            params['目标值'] ?? params['设定时间'] ?? params['目标时间'];
        if (targetVal != null && targetVal.toString().isNotEmpty) {
          list.add(MapEntry('设定时间', targetVal.toString()));
          handledKeys.addAll(['目标值', '设定时间', '目标时间']);
        }
        final afterSummary =
            _formatBranchActionSummary(params['出现时执行']);
        if (afterSummary != null) {
          list.add(MapEntry('时间后执行', afterSummary));
        }
        handledKeys.addAll(['出现时执行', '时间后执行']);
        final beforeSummary =
            _formatBranchActionSummary(params['未出现时执行']);
        if (beforeSummary != null) {
          list.add(MapEntry('时间前执行', beforeSummary));
        }
        handledKeys.addAll(['未出现时执行', '时间前执行']);
        break;

      case '逻辑脚本-数值对比':
        if (params['点击文本'] != null && params['点击文本'].toString().isNotEmpty) {
          list.add(MapEntry('点击文本', params['点击文本'].toString()));
          handledKeys.add('点击文本');
        }
        final cmp = '${params['对比方式'] ?? ''} ${params['目标值'] ?? ''}'.trim();
        if (cmp.isNotEmpty) {
          list.add(MapEntry('对比规则', cmp));
          handledKeys.addAll(['对比方式', '目标值']);
        }
        handledKeys.addAll(['多个筛选', '在...之后搜索', '在此之后', '在...之前搜索', '在此之前']);
        final cmpFilter = params['多个筛选'];
        if (cmpFilter != null && cmpFilter != 1) {
          String filterStr = '第$cmpFilter个';
          if (cmpFilter == 0) {
            filterStr = '随机';
          } else if (cmpFilter is num && cmpFilter < 0) {
            filterStr = '倒数第${-cmpFilter}个';
          }
          list.add(MapEntry('多个筛选', filterStr));
        }
        final cmpAfter = params['在...之后搜索'] ?? params['在此之后'];
        if (cmpAfter != null && cmpAfter.toString().isNotEmpty) {
          list.add(MapEntry('在后搜索', cmpAfter.toString()));
        }
        final cmpBefore = params['在...之前搜索'] ?? params['在此之前'];
        if (cmpBefore != null && cmpBefore.toString().isNotEmpty) {
          list.add(MapEntry('在前搜索', cmpBefore.toString()));
        }
        final satisfiedSummary =
            _formatBranchActionSummary(params['出现时执行']);
        if (satisfiedSummary != null) {
          list.add(MapEntry('满足执行', satisfiedSummary));
        }
        handledKeys.addAll(['出现时执行', '满足执行']);
        final unsatisfiedSummary =
            _formatBranchActionSummary(params['未出现时执行']);
        if (unsatisfiedSummary != null) {
          list.add(MapEntry('不满足执行', unsatisfiedSummary));
        }
        handledKeys.addAll(['未出现时执行', '不满足执行']);
        break;

      case '脚本替换':
      case '执行本地脚本集':
        final setPath = params['脚本集'] ?? script.targetScriptPath;
        if (setPath != null && setPath.toString().isNotEmpty) {
          list.add(MapEntry('绑定脚本', path.basename(setPath.toString())));
          handledKeys.add('脚本集');
        }
        break;

      case '控制脚本开关':
        if (params['脚本序号'] != null && params['脚本序号'].toString().isNotEmpty) {
          list.add(MapEntry('目标序号', params['脚本序号'].toString()));
          handledKeys.add('脚本序号');
        }
        if (params['开关动作'] != null && params['开关动作'].toString().isNotEmpty) {
          list.add(MapEntry('更改为', params['开关动作'].toString()));
          handledKeys.add('开关动作');
        }
        break;

      case '设置Cookie':
        handledKeys.add('设置后刷新页面');
        if (params['设置后刷新页面'] == false) {
          list.add(const MapEntry('刷新页面', '否'));
        }
        if (params['账号存档名称'] != null && params['账号存档名称'].toString().isNotEmpty) {
          list.add(MapEntry('账号存档', params['账号存档名称'].toString()));
          handledKeys.add('账号存档名称');
        } else if (params['Cookie名称'] != null && params['Cookie名称'].toString().isNotEmpty) {
          list.add(MapEntry('Cookie', '${params['Cookie名称']}=${params['Cookie值'] ?? ''}'));
          handledKeys.addAll(['Cookie名称', 'Cookie值']);
        }
        break;

      case '清除Cookie':
        handledKeys.addAll(['清除全部站点', '清除后刷新页面']);
        if (params['清除全部站点'] == true) {
          list.add(const MapEntry('范围', '全部站点'));
        }
        if (params['清除后刷新页面'] == false) {
          list.add(const MapEntry('刷新页面', '否'));
        }
        break;

      case '脚本停止':
      case '脚本暂停':
        handledKeys.add('执行完成提醒');
        if (params['执行完成提醒'] == true) {
          list.add(const MapEntry('完成提醒', '是'));
        }
        break;

      case '提取文字':
        if (params['CSS选择器'] != null && params['CSS选择器'].toString().isNotEmpty) {
          list.add(MapEntry('CSS选择器', params['CSS选择器'].toString()));
          handledKeys.add('CSS选择器');
        }
        handledKeys.addAll([
          '提取方式',
          '在此之后',
          '在此之前',
          '多个筛选',
          '正则预处理',
          '属性',
          '变量名',
        ]);
        if (params['提取方式'] == '前后文截取') {
          list.add(const MapEntry('提取方式', '前后文截取'));
          final afterStr = params['在此之后']?.toString() ?? '';
          if (afterStr.isNotEmpty) {
            list.add(MapEntry('在后截取', afterStr));
          }
          final beforeStr = params['在此之前']?.toString() ?? '';
          if (beforeStr.isNotEmpty) {
            list.add(MapEntry('在前截取', beforeStr));
          }
          final extFilter = params['多个筛选'];
          if (extFilter != null && extFilter != 1) {
            String filterStr = '第$extFilter个';
            if (extFilter == 0) {
              filterStr = '随机';
            } else if (extFilter is num && extFilter < 0) {
              filterStr = '倒数第${-extFilter}个';
            }
            list.add(MapEntry('多个筛选', filterStr));
          }
        }
        final extractRegex = params['正则预处理']?.toString().trim();
        if (extractRegex != null && extractRegex.isNotEmpty) {
          list.add(MapEntry('正则预处理', extractRegex));
        }
        final attr = params['属性']?.toString().trim();
        if (attr != null && attr.isNotEmpty && attr != 'text') {
          list.add(MapEntry('属性', attr));
        }
        final varName = params['变量名'];
        if (varName != null && varName.toString().isNotEmpty) {
          list.add(MapEntry('保存变量', varName.toString()));
        }
        break;

      default:
        // 通用降级文本
        final content = _getScriptContent(script);
        if (content.isNotEmpty) {
          list.add(MapEntry('内容', content));
        }
        break;
    }

    // 通用支持：若用户 params 中还包含其他未展示的非空键，优雅补充展示
    params.forEach((key, val) {
      if (!handledKeys.contains(key) &&
          key != '重复次数' &&
          key != '超时时间' &&
          key != '超时单位' &&
          key != '执行延迟' &&
          key != 'isEnabled' &&
          key != '未找到时跳过' &&
          key != '目标等待' &&
          key != '执行每个脚本前执行' &&
          key != '执行每个脚本后执行' &&
          key != '执行完成提醒' &&
          val != null &&
          val != false &&
          val.toString().trim().isNotEmpty &&
          !key.startsWith('_')) {
        list.add(MapEntry(key, val.toString()));
      }
    });

    // 重复次数仅在 > 1 时显示，避免默认 1 次占用版面
    final rawRepeat = int.tryParse((params['重复次数'] ?? 1).toString()) ?? 1;
    if (rawRepeat > 1) {
      list.add(MapEntry('重复次数', '$rawRepeat'));
    }

    // 前置/后置嵌套脚本格式化摘要展示，避免直接吐出原始 Map 字符串
    final beforeSub = _formatBranchActionSummary(params['执行每个脚本前执行']);
    if (beforeSub != null) {
      list.add(MapEntry('前置脚本', beforeSub));
    }
    final afterSub = _formatBranchActionSummary(params['执行每个脚本后执行']);
    if (afterSub != null) {
      list.add(MapEntry('后置脚本', afterSub));
    }

    if (params['未找到时跳过'] == false) {
      list.add(const MapEntry('未找到', '阻断报错'));
    }

    // 通用字段：执行延迟 (若设置且大于0)
    if (params['执行延迟'] != null && params['执行延迟'] is num && params['执行延迟'] > 0) {
      list.add(MapEntry('执行延迟', '${params['执行延迟']}ms'));
    }

    return list;
  }

  Widget _buildScriptItem(
      BuildContext context, ScriptProvider scriptProvider, int index) {
    final script = scriptProvider.scripts[index];
    final isCurrent = scriptProvider.isExecuting &&
        scriptProvider.currentScriptIndex == index;
    final details = _extractScriptDetails(script);

    return GestureDetector(
      onTap: () {
        if (!_guardNotExecuting(context, scriptProvider)) return;
        showDialog(
          context: context,
          builder: (context) => AddScriptDialog(
            script: script,
            index: index,
          ),
        );
      },
      onLongPress: () {
        if (!_guardNotExecuting(context, scriptProvider)) return;
        _showScriptContextMenu(context, scriptProvider, index);
      },
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: double.infinity,
        color: isCurrent ? Colors.blue.withValues(alpha: 0.3) : null,
        padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 结构化多行键值对列表（与原版图片排版风格完全一致）
            ...details.asMap().entries.map((entry) {
              final detailIdx = entry.key;
              final item = entry.value;
              final isFirstRow = detailIdx == 0;

              return Padding(
                padding: const EdgeInsets.only(bottom: 2.5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 左侧标签列 (固定宽度 52px，左对齐，柔和灰白色)
                    SizedBox(
                      width: 52,
                      child: Text(
                        item.key,
                        style: TextStyle(
                          color: script.isEnabled ? Colors.white70 : Colors.white38,
                          fontSize: 10.5,
                          height: 1.25,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    // 右侧内容列 (第一行适当提亮，支持折行与溢出保护)
                    Expanded(
                      child: Text(
                        item.value,
                        style: TextStyle(
                          color: script.isEnabled
                              ? (isFirstRow ? Colors.white : Colors.white.withValues(alpha: 0.9))
                              : Colors.white38,
                          fontSize: 10.5,
                          fontWeight: isFirstRow ? FontWeight.w600 : FontWeight.normal,
                          decoration: script.isEnabled ? null : TextDecoration.lineThrough,
                          height: 1.25,
                        ),
                        maxLines: item.key.contains('网址') ? 2 : 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    // 第一行右上角展示清晰纯文本数字序号 (完全契合用户参考图)
                    if (isFirstRow)
                      Padding(
                        padding: const EdgeInsets.only(left: 4),
                        child: Text(
                          '${index + 1}',
                          style: TextStyle(
                            color: script.isEnabled ? Colors.white : Colors.white38,
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                  ],
                ),
              );
            }),

            // Status Line (正在执行状态，进度条)
            if (scriptProvider.isExecuting &&
                script.status != ScriptStatus.idle) ...[
              const SizedBox(height: 3),
              Row(
                children: [
                  _getStatusIcon(script.status),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _getStatusText(script),
                          style: TextStyle(
                            color: _getStatusColor(script.status),
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (script.progress != null &&
                            script.progress! >= 0 &&
                            script.progress! <= 1.0) ...[
                          const SizedBox(height: 2),
                          LinearProgressIndicator(
                            value: script.progress,
                            backgroundColor: Colors.white24,
                            valueColor: AlwaysStoppedAnimation<Color>(
                                _getStatusColor(script.status)),
                            minHeight: 2,
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ],

            // 分割线：脚本与脚本之间
            if (index < scriptProvider.scripts.length - 1)
              const Divider(color: Colors.white12, height: 8, thickness: 0.7),
          ],
        ),
      ),
    );
  }

  void _showScriptContextMenu(
      BuildContext parentContext, ScriptProvider scriptProvider, int index) {
    final script = scriptProvider.scripts[index];
    final rawRepeat = int.tryParse((script.params['重复次数'] ?? 1).toString()) ?? 1;
    final currentRepeat = rawRepeat > 0 ? rawRepeat : 1;

    showModalBottomSheet(
      context: parentContext,
      backgroundColor: const Color(0xFF2C2C2C),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      isScrollControlled: true,
      builder: (sheetContext) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 禁用/启用
              ListTile(
                leading: Icon(
                  script.isEnabled ? Icons.visibility_off : Icons.visibility,
                  color: Colors.white,
                ),
                title: Text(
                  script.isEnabled ? '禁用' : '启用',
                  style: const TextStyle(color: Colors.white),
                ),
                onTap: () {
                  scriptProvider.toggleScriptEnabled(index, !script.isEnabled);
                  Navigator.pop(sheetContext);
                },
              ),
              const Divider(color: Colors.white24, height: 1),

              // 复制
              ListTile(
                leading: const Icon(Icons.copy, color: Colors.white),
                title: const Text('复制', style: TextStyle(color: Colors.white)),
                onTap: () {
                  final copied = scriptProvider.duplicateScript(index);
                  if (copied != null) {
                    scriptProvider.addScript(copied);
                  }
                  Navigator.pop(sheetContext);
                },
              ),
              const Divider(color: Colors.white24, height: 1),

              // 在前粘贴脚本
              ListTile(
                leading: const Icon(Icons.content_paste, color: Colors.white),
                title:
                    const Text('在前粘贴脚本', style: TextStyle(color: Colors.white)),
                onTap: () {
                  final copied = scriptProvider.duplicateScript(index);
                  if (copied != null) {
                    scriptProvider.insertScript(index, copied);
                  }
                  Navigator.pop(sheetContext);
                },
              ),
              const Divider(color: Colors.white24, height: 1),

              // 删除
              ListTile(
                leading: const Icon(Icons.delete, color: Colors.red),
                title: const Text('删除', style: TextStyle(color: Colors.red)),
                onTap: () {
                  scriptProvider.removeScript(index);
                  Navigator.pop(sheetContext);
                },
              ),
              const Divider(color: Colors.white24, height: 1),

              // 在前插入新脚本
              ListTile(
                leading:
                    const Icon(Icons.add_circle_outline, color: Colors.white),
                title: const Text('在前插入新脚本',
                    style: TextStyle(color: Colors.white)),
                onTap: () async {
                  Navigator.pop(sheetContext);
                  if (!parentContext.mounted) return;

                  // Show index info on screen
                  ScaffoldMessenger.of(parentContext).showSnackBar(
                    SnackBar(
                      content: Text('准备在位置 $index 插入 (序号${index + 1}之前)'),
                      duration: const Duration(seconds: 2),
                    ),
                  );

                  final result = await showDialog<Script>(
                    context: parentContext,
                    builder: (context) => const AddScriptDialog(),
                  );
                  if (result != null &&
                      parentContext.mounted &&
                      !scriptProvider.isExecuting) {
                    final insertPos = index <= scriptProvider.scripts.length
                        ? index
                        : scriptProvider.scripts.length;
                    scriptProvider.insertScript(insertPos, result);

                    ScaffoldMessenger.of(parentContext).showSnackBar(
                      SnackBar(
                        content: Text(
                            '已插入到位置 $insertPos，现在共${scriptProvider.scripts.length}个脚本'),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  }
                },
              ),
              const Divider(color: Colors.white24, height: 1),

              // 循环次数
              ListTile(
                leading: const Icon(Icons.repeat, color: Colors.white),
                title: const Text('循环次数', style: TextStyle(color: Colors.white)),
                trailing: Text(
                  '$currentRepeat次',
                  style: const TextStyle(color: Colors.white54, fontSize: 13),
                ),
                onTap: () {
                  Navigator.pop(sheetContext);
                  if (!parentContext.mounted) return;
                  _showRepeatCountDialog(parentContext, scriptProvider, index);
                },
              ),
            ],
          ),
        );
      },
    );
  }

  /// 弹出单个脚本循环次数设置框
  Future<void> _showRepeatCountDialog(
      BuildContext context, ScriptProvider scriptProvider, int index) async {
    if (index < 0 || index >= scriptProvider.scripts.length) return;
    final script = scriptProvider.scripts[index];
    final rawRepeat = int.tryParse((script.params['重复次数'] ?? 1).toString()) ?? 1;
    final currentRepeat = rawRepeat > 0 ? rawRepeat : 1;

    final result = await showDialog<String>(
      context: context,
      builder: (_) => _RepeatCountDialog(initialCount: currentRepeat),
    );

    if (result == null || index >= scriptProvider.scripts.length) return;

    final parsed = int.tryParse(result.trim());
    final newCount = (parsed != null && parsed >= 1) ? parsed : 1;
    final latestScript = scriptProvider.scripts[index];
    final updatedParams = Map<String, dynamic>.from(latestScript.params);
    updatedParams['重复次数'] = newCount;

    final updatedScript = Script(
      type: latestScript.type,
      params: updatedParams,
      isEnabled: latestScript.isEnabled,
    )
      ..targetScriptPath = latestScript.targetScriptPath
      ..status = latestScript.status
      ..statusMessage = latestScript.statusMessage
      ..progress = latestScript.progress;

    scriptProvider.updateScript(index, updatedScript);

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已设置第 ${index + 1} 项循环次数为 $newCount 次'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Widget _buildExecutingActions(ScriptProvider scriptProvider) {
    return Row(
      children: [
        // Pause/Resume button
        Expanded(
          child: InkWell(
            onTap: () {
              if (scriptProvider.isPaused) {
                scriptProvider.resumeExecution();
              } else {
                scriptProvider.pauseExecution();
              }
            },
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Icon(
                scriptProvider.isPaused ? Icons.play_arrow : Icons.pause,
                color: Colors.white,
                size: 24,
              ),
            ),
          ),
        ),
        // Vertical divider
        Container(width: 1, color: Colors.white),
        // Stop button
        Expanded(
          child: InkWell(
            onTap: () => scriptProvider.stopExecution(),
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: const Text(
                '停止',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                ),
              ),
            ),
          ),
        ),
        // Vertical divider
        Container(width: 1, color: Colors.white),
        // Counts display
        Expanded(
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  '失败${scriptProvider.failureCount}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                  ),
                ),
                Text(
                  '成功${scriptProvider.successCount}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildIdleActions(
      BuildContext context, ScriptProvider scriptProvider) {
    return Row(
      children: [
        // Execute button
        Expanded(
          child: InkWell(
            onTap: scriptProvider.isRecording ? null : onExecute,
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                '执行',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color:
                      scriptProvider.isRecording ? Colors.grey : Colors.white,
                  fontSize: 12,
                ),
              ),
            ),
          ),
        ),
        // Vertical divider
        Container(width: 1, color: Colors.white),
        // Load button
        Expanded(
          child: InkWell(
            onTap: () {
              _handleLoadScript(context, scriptProvider);
            },
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: const Text(
                '读取',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                ),
              ),
            ),
          ),
        ),
        // Vertical divider
        Container(width: 1, color: Colors.white),
        // Menu button (3 dots)
        Expanded(
          child: PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, color: Colors.white, size: 20),
            color: Colors.black87,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            onSelected: (value) async {
              if (value == 'share') {
                _showShareDialog(context, scriptProvider);
              } else if (value == 'clear') {
                scriptProvider.clearScripts();
              } else if (value == 'save') {
                _showSaveDialog(context, scriptProvider);
              } else if (value == 'guide') {
                try {
                  final content = await rootBundle.loadString('assets/guide.html');
                  if (context.mounted) {
                    final bp = Provider.of<BrowserProvider>(context, listen: false);
                    final tab = bp.currentTab;
                    if (tab != null) {
                      tab.url = 'file:///guide.html';
                      tab.title = 'Auok 浏览器 - 脚本使用教程';
                      final idx = bp.tabs.indexOf(tab);
                      if (idx != -1) {
                        bp.updateTabInfo(idx, tab.url, tab.title);
                      }
                      await tab.controller?.loadData(
                        data: content,
                        mimeType: 'text/html',
                        encoding: 'utf-8',
                        baseUrl: WebUri('file:///guide.html'),
                        historyUrl: WebUri('file:///guide.html'),
                      );
                    }
                  }
                } catch (e) {
                  debugPrint('Load guide.html failed: $e');
                }
              } else if (value == 'test_page') {
                try {
                  final content = await rootBundle.loadString('assets/test_page.html');
                  if (context.mounted) {
                    final bp = Provider.of<BrowserProvider>(context, listen: false);
                    final tab = bp.currentTab;
                    if (tab != null) {
                      tab.url = 'file:///test_page.html';
                      tab.title = 'Auok 脚本引擎全功能交互式测试基准页';
                      final idx = bp.tabs.indexOf(tab);
                      if (idx != -1) {
                        bp.updateTabInfo(idx, tab.url, tab.title);
                      }
                      await tab.controller?.loadData(
                        data: content,
                        mimeType: 'text/html',
                        encoding: 'utf-8',
                        baseUrl: WebUri('file:///test_page.html'),
                        historyUrl: WebUri('file:///test_page.html'),
                      );
                    }
                  }
                } catch (e) {
                  debugPrint('Load test_page.html failed: $e');
                }
              }
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'guide',
                child: Row(
                  children: [
                    Icon(Icons.help_outline, color: Colors.lightBlueAccent, size: 18),
                    SizedBox(width: 8),
                    Text('使用教程', style: TextStyle(color: Colors.white)),
                  ],
                ),
              ),
              const PopupMenuItem(
                value: 'test_page',
                child: Row(
                  children: [
                    Icon(Icons.science_outlined, color: Colors.amberAccent, size: 18),
                    SizedBox(width: 8),
                    Text('测试网页', style: TextStyle(color: Colors.white)),
                  ],
                ),
              ),
              const PopupMenuDivider(height: 1),
              const PopupMenuItem(
                value: 'share',
                child: Text('分享', style: TextStyle(color: Colors.white)),
              ),
              const PopupMenuItem(
                value: 'clear',
                child: Text('清空', style: TextStyle(color: Colors.white)),
              ),
              const PopupMenuItem(
                value: 'save',
                child: Text('保存', style: TextStyle(color: Colors.white)),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 格式化逻辑分支或前置/后置内联子脚本摘要
  String? _formatBranchActionSummary(dynamic branchVal) {
    if (branchVal is! Map) return null;
    final child = Script.fromUserMap(Map<String, dynamic>.from(branchVal));
    final detail = _getScriptContent(child).trim();
    return detail.isNotEmpty ? '${child.type} ($detail)' : child.type;
  }

  String _getScriptContent(Script script) {
    final params = script.params;
    switch (script.type) {
      case '点击文字':
        final filter = params['多个筛选'];
        String filterStr = '';
        if (filter != null) {
          if (filter == 0) {
            filterStr = ' [随机]';
          } else if (filter < 0) {
            filterStr = ' [倒数第${-filter}个]';
          } else {
            filterStr = ' [第$filter个]';
          }
        }
        return '点击: ${params['点击文本'] ?? ''}$filterStr';
      case '点击图片':
        final imgFilter = params['多个筛选'];
        String imgFilterStr = '';
        if (imgFilter != null) {
          if (imgFilter == 0) {
            imgFilterStr = ' [随机]';
          } else if (imgFilter < 0) {
            imgFilterStr = ' [倒数第${-imgFilter}个]';
          } else {
            imgFilterStr = ' [第$imgFilter个]';
          }
        }
        return '点击图片$imgFilterStr';
      case '输入框提交':
        final List<String> parts = [];
        if (params['提交按钮文字'] != null &&
            params['提交按钮文字'].toString().isNotEmpty) {
          parts.add('提交: ${params['提交按钮文字']}');
        }
        final formData = params['表单数据'];
        if (formData is Map && formData.isNotEmpty) {
          parts.addAll(formData.entries.map((e) => '${e.key}: ${e.value}'));
        }
        if (parts.isEmpty && params['输入空以当前值提交'] == true) {
          return '以当前值提交';
        }
        return parts.join('\n');
      case '进入网址':
        return '网址: ${params['网址'] ?? ''}';
      case '间隔时间':
        final h = params['时间间隔-小时'] ?? 0;
        final m = params['时间间隔-分钟'] ?? 0;
        final s = params['时间间隔-秒'] ?? 0;
        return '等待: $h时$m分$s秒';
      case '跳转脚本':
        return '跳转到: ${params['跳转标签'] ?? ''}';
      case '延时脚本':
        return '延时: ${params['延时时间'] ?? 0}ms';
      case '逻辑脚本-出现文字':
        return '检测: ${params['出现文字'] ?? ''}';
      case '逻辑脚本-时间对比':
        return '时间: ${params['目标值'] ?? params['设定时间'] ?? params['目标时间'] ?? ''}';
      case '逻辑脚本-数值对比':
        return '对比: ${params['对比方式'] ?? '>'} ${params['目标值'] ?? ''}';
      case '刷新网页':
        return '刷新当前页面';
      case '网页后退':
        return '后退';
      case '网页前进':
        return '前进';
      case '脚本停止':
        return '停止运行';
      case '脚本暂停':
        return '暂停运行';
      case '自定义JS':
        final path = params['jsFilePath']?.toString();
        if (path != null && path.isNotEmpty) {
          final filename = path.split(RegExp(r'[\\/]')).last;
          return '文件: $filename';
        }
        final code = (params['代码'] ?? params['js内容'] ?? '').toString().trim();
        if (code.isNotEmpty) {
          final firstLine = code.split('\n').first.trim();
          return firstLine.length > 25 ? '${firstLine.substring(0, 25)}...' : firstLine;
        }
        return 'JS代码块';
      default:
        if (params.containsKey('执行延迟')) {
          return '延迟: ${params['执行延迟']}ms';
        }
        return '';
    }
  }

  Widget _getStatusIcon(ScriptStatus status) {
    switch (status) {
      case ScriptStatus.success:
        return const Icon(Icons.check, color: Colors.green, size: 12);
      case ScriptStatus.skipped:
        return const Icon(Icons.skip_next, color: Colors.amber, size: 12);
      case ScriptStatus.failure:
        return const Icon(Icons.close, color: Colors.red, size: 12);
      case ScriptStatus.waiting:
        return const Icon(Icons.access_time, color: Colors.orange, size: 12);
      case ScriptStatus.running:
        return const Icon(Icons.arrow_forward, color: Colors.blue, size: 12);
      default:
        return const SizedBox.shrink();
    }
  }

  Color _getStatusColor(ScriptStatus status) {
    switch (status) {
      case ScriptStatus.success:
        return Colors.green;
      case ScriptStatus.skipped:
        return Colors.amber;
      case ScriptStatus.failure:
        return Colors.red;
      case ScriptStatus.waiting:
        return Colors.orange;
      case ScriptStatus.running:
        return Colors.blue;
      default:
        return Colors.grey;
    }
  }

  String _getStatusText(Script script) {
    if (script.statusMessage != null) {
      return script.statusMessage!;
    }
    switch (script.status) {
      case ScriptStatus.success:
        return '成功';
      case ScriptStatus.skipped:
        return '已跳过';
      case ScriptStatus.failure:
        return '失败';
      case ScriptStatus.waiting:
        return '等待中';
      case ScriptStatus.running:
        return '执行中';
      default:
        return '';
    }
  }

  Future<void> _handleSaveScript(
      BuildContext context, ScriptProvider scriptProvider) async {
    try {
      final String? existingFilePath = scriptProvider.currentScriptFilePath;
      String filePath;

      if (existingFilePath == null || existingFilePath.isEmpty) {
        // First-time save: ask for filename and use default directory
        final String defaultDir = await FileManager.getScriptDirectory();

        if (!context.mounted) return;

        // Show filename input dialog
        final filename = await showDialog<String>(
          context: context,
          builder: (_) => _ScriptFilenameDialog(
            initialName: 'script_${DateTime.now().millisecondsSinceEpoch}',
          ),
        );

        if (filename == null || filename.isEmpty) return;

        // Create full file path in default directory
        filePath = path.join(defaultDir, '$filename.json');
      } else {
        // Overwrite existing file
        filePath = existingFilePath;
      }

      // Get script content and save
      final scriptContent = scriptProvider.exportScript();
      final file = File(filePath);
      await file.writeAsString(scriptContent);

      // Update file path in provider
      scriptProvider.updateScriptFilePath(filePath);

      // Show success message
      if (context.mounted) {
        final String message = existingFilePath == null
            ? '脚本已保存到: Auok/脚本/${path.basename(filePath)}'
            : '脚本已更新';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(message),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('保存失败: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  Future<void> _handleShareScript(
      BuildContext context, ScriptProvider scriptProvider) async {
    try {
      final String? filePath = scriptProvider.currentScriptFilePath;

      // Check if script is saved
      if (filePath == null ||
          filePath.isEmpty ||
          !await FileManager.fileExists(filePath)) {
        // Show warning: file not saved
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('你还没有保存文件，请先保存'),
              backgroundColor: Colors.orange,
              duration: Duration(seconds: 2),
            ),
          );
        }
        return;
      }

      // Share the saved file
      final result = await Share.shareXFiles(
        [XFile(filePath)],
        subject: '脚本分享',
        text: '这是我的浏览器自动化脚本',
      );

      if (context.mounted && result.status == ShareResultStatus.success) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('分享成功'),
            backgroundColor: Colors.green,
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('分享失败: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  Future<void> _handleLoadScript(
      BuildContext context, ScriptProvider scriptProvider) async {
    try {
      final savedScripts = await FileManager.getSavedScripts();

      if (!context.mounted) return;

      await showDialog(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setState) {
            return AlertDialog(
              backgroundColor: const Color(0xFF2C2C2C),
              title: const Text('选择脚本', style: TextStyle(color: Colors.white)),
              content: SizedBox(
                width: double.maxFinite,
                height: 300,
                child: savedScripts.isEmpty
                    ? const Center(
                        child: Text(
                          '暂无保存的脚本',
                          style: TextStyle(color: Colors.white54),
                        ),
                      )
                    : ListView.builder(
                        itemCount: savedScripts.length,
                        itemBuilder: (context, index) {
                          final file = savedScripts[index];
                          final fileName = path.basename(file.path);
                          return ListTile(
                            title: Text(
                              fileName,
                              style: const TextStyle(color: Colors.white),
                            ),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete, color: Colors.red),
                              onPressed: () async {
                                await FileManager.deleteFile(file.path);
                                setState(() {
                                  savedScripts.removeAt(index);
                                });
                              },
                            ),
                            onTap: () {
                              Navigator.pop(context, file.path);
                            },
                          );
                        },
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('取消', style: TextStyle(color: Colors.white54)),
                ),
                TextButton(
                  onPressed: () {
                    Navigator.pop(context, 'import_external');
                  },
                  child: const Text('从外部文件导入...', style: TextStyle(color: Colors.blue)),
                ),
              ],
            );
          },
        ),
      ).then((result) async {
        if (result == null) return;
        
        String? filePath;

        if (result == 'import_external') {
          // Get default script directory
          final String defaultDir = await FileManager.getScriptDirectory();

          // Let user pick a JSON file
          // Note: initialDirectory is not supported on Android, so we only use it on iOS
          FilePickerResult? pickResult = await FilePicker.platform.pickFiles(
            dialogTitle: '选择脚本文件',
            type: FileType.any,
            initialDirectory: Platform.isIOS ? defaultDir : null,
          );

          if (pickResult == null || pickResult.files.single.path == null) return;
          filePath = pickResult.files.single.path!;
        } else {
          filePath = result as String;
        }

        final targetTab = scriptProvider.currentTab;
        if (targetTab == null || targetTab.isExecutingScript) return;

        final lowerPath = filePath.toLowerCase();
        if (!lowerPath.endsWith('.json') && !lowerPath.endsWith('.zds')) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('请选择 .json 或 .zds 格式的脚本文件'),
                backgroundColor: Colors.orange,
              ),
            );
          }
          return;
        }

        final file = File(filePath);
        final content = await file.readAsString();

        // 严格导入到发起读取时的目标标签页（不受期间切页影响）
        scriptProvider.importScriptToTab(content, targetTab, filePath);

        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('已加载: ${path.basename(filePath)}'),
              backgroundColor: Colors.green,
              duration: const Duration(seconds: 2),
            ),
          );
        }
      });
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('读取失败: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  void _showShareDialog(BuildContext context, ScriptProvider scriptProvider) {
    _handleShareScript(context, scriptProvider);
  }

  void _showSaveDialog(BuildContext context, ScriptProvider scriptProvider) {
    _handleSaveScript(context, scriptProvider);
  }
}

/// 单个脚本循环次数设置弹窗，由内部 State 管理输入控制器生命周期，避免关闭动画期间提前释放
class _RepeatCountDialog extends StatefulWidget {
  final int initialCount;

  const _RepeatCountDialog({required this.initialCount});

  @override
  State<_RepeatCountDialog> createState() => _RepeatCountDialogState();
}

class _RepeatCountDialogState extends State<_RepeatCountDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: '${widget.initialCount}');
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit([String? value]) {
    FocusManager.instance.primaryFocus?.unfocus();
    Navigator.pop(context, value ?? _controller.text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF2C2C2C),
      title: const Text('设置循环次数', style: TextStyle(color: Colors.white)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '设置该脚本单次执行时的循环次数（至少为 1）',
            style: TextStyle(color: Colors.white70, fontSize: 12),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              hintText: '默认 1 次',
              hintStyle: TextStyle(color: Colors.white54),
              suffixText: '次',
              suffixStyle: TextStyle(color: Colors.white54),
              enabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Colors.white54),
              ),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Colors.blue),
              ),
            ),
            onSubmitted: _submit,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            FocusManager.instance.primaryFocus?.unfocus();
            Navigator.pop(context);
          },
          child: const Text('取消', style: TextStyle(color: Colors.white54)),
        ),
        TextButton(
          onPressed: () => _submit(),
          child: const Text('确定', style: TextStyle(color: Colors.blue)),
        ),
      ],
    );
  }
}

/// 脚本保存文件名输入框弹窗（内部托管并安全释放 TextEditingController）
class _ScriptFilenameDialog extends StatefulWidget {
  final String initialName;

  const _ScriptFilenameDialog({required this.initialName});

  @override
  State<_ScriptFilenameDialog> createState() => _ScriptFilenameDialogState();
}

class _ScriptFilenameDialogState extends State<_ScriptFilenameDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF2C2C2C),
      title: const Text('输入文件名', style: TextStyle(color: Colors.white)),
      content: TextField(
        controller: _controller,
        autofocus: true,
        style: const TextStyle(color: Colors.white),
        decoration: const InputDecoration(
          hintText: '脚本名称',
          hintStyle: TextStyle(color: Colors.white54),
          suffixText: '.json',
          suffixStyle: TextStyle(color: Colors.white54),
          enabledBorder: UnderlineInputBorder(
            borderSide: BorderSide(color: Colors.white54),
          ),
          focusedBorder: UnderlineInputBorder(
            borderSide: BorderSide(color: Colors.blue),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消', style: TextStyle(color: Colors.white)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('保存', style: TextStyle(color: Colors.blue)),
        ),
      ],
    );
  }
}
