import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/browser_provider.dart';
import '../providers/script_provider.dart';
import '../models/script.dart';
import '../theme/app_dialog_theme.dart';

class GlobalSettingsDialog extends StatefulWidget {
  const GlobalSettingsDialog({super.key});

  @override
  State<GlobalSettingsDialog> createState() => _GlobalSettingsDialogState();
}

class _GlobalSettingsDialogState extends State<GlobalSettingsDialog> {
  late TextEditingController _delayController;
  late TextEditingController _loopCountController;

  String _timeUnit = '毫秒';
  String _executionMode = '极速';

  @override
  void initState() {
    super.initState();
    final scriptProvider = context.read<ScriptProvider>();
    _delayController = TextEditingController(
      text: (scriptProvider.executionDelay ~/
              scriptProvider.delayTimeUnit.multiplier)
          .toString(),
    );
    _loopCountController = TextEditingController(
      text: scriptProvider.originalLoopCount.toString(),
    );

    _timeUnit = scriptProvider.delayTimeUnit.label;
    _executionMode = scriptProvider.executionMode;
  }

  @override
  void dispose() {
    _delayController.dispose();
    _loopCountController.dispose();

    super.dispose();
  }

  Widget _buildModeOption(String mode, String desc, AppDialogTheme theme) {
    final isSelected = _executionMode == mode;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => setState(() => _executionMode = mode),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
          decoration: BoxDecoration(
            color: isSelected ? theme.accentSoft : theme.cardBg,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: isSelected ? theme.accent : theme.borderColor,
              width: isSelected ? 1.4 : 0.8,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                mode,
                style: TextStyle(
                  color: isSelected ? theme.accent : theme.textPrimary,
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                desc,
                style: TextStyle(
                  color: theme.textSecondary,
                  fontSize: 10,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    bool isDark = true;
    try {
      isDark = Provider.of<BrowserProvider>(context, listen: true).isDarkMode;
    } catch (_) {}
    final theme = AppDialogTheme.of(context, isDarkOverride: isDark);

    return Dialog(
      backgroundColor: theme.surfaceBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppDialogTheme.dialogRadius),
        side: BorderSide(color: theme.borderColor),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(20.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.tune_rounded, size: 18, color: theme.accent),
                    const SizedBox(width: 6),
                    Text(
                      '全局',
                      style: TextStyle(
                        color: theme.textPrimary,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // 执行模式
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    SizedBox(
                      width: 80,
                      child: Text(
                        '运行模式',
                        style: TextStyle(color: theme.textPrimary),
                      ),
                    ),
                    _buildModeOption('极速', '不等整页直接跑', theme),
                    const SizedBox(width: 8),
                    _buildModeOption('稳定', '等页面就绪再跑', theme),
                  ],
                ),
                const SizedBox(height: 16),

                // 执行延迟
                Row(
                  children: [
                    SizedBox(
                      width: 80,
                      child: Text(
                        '执行延迟',
                        style: TextStyle(color: theme.textPrimary),
                      ),
                    ),
                    Expanded(
                      child: TextField(
                        controller: _delayController,
                        style: TextStyle(color: theme.textPrimary),
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: theme.inputBg,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                                AppDialogTheme.inputRadius),
                            borderSide: BorderSide(color: theme.borderColor),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                                AppDialogTheme.inputRadius),
                            borderSide: BorderSide(color: theme.borderColor),
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: theme.inputBg,
                        borderRadius:
                            BorderRadius.circular(AppDialogTheme.inputRadius),
                        border: Border.all(color: theme.borderColor),
                      ),
                      child: DropdownButton<String>(
                        value: _timeUnit,
                        dropdownColor: theme.cardBg,
                        style: TextStyle(color: theme.textPrimary),
                        underline: Container(),
                        items: const [
                          DropdownMenuItem(value: '毫秒', child: Text('毫秒')),
                          DropdownMenuItem(value: '秒', child: Text('秒')),
                          DropdownMenuItem(value: '分钟', child: Text('分钟')),
                        ],
                        onChanged: (value) {
                          if (value != null) {
                            setState(() => _timeUnit = value);
                          }
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),

                // 循环次数
                Row(
                  children: [
                    SizedBox(
                      width: 80,
                      child: Text(
                        '循环次数',
                        style: TextStyle(color: theme.textPrimary),
                      ),
                    ),
                    Expanded(
                      child: TextField(
                        controller: _loopCountController,
                        style: TextStyle(color: theme.textPrimary),
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: theme.inputBg,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                                AppDialogTheme.inputRadius),
                            borderSide: BorderSide(color: theme.borderColor),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                                AppDialogTheme.inputRadius),
                            borderSide: BorderSide(color: theme.borderColor),
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),

                // 按钮
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    Expanded(
                      child: TextButton(
                        onPressed: () => Navigator.pop(context),
                        style: TextButton.styleFrom(
                          backgroundColor: theme.cardBg,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                            side: BorderSide(color: theme.borderColor),
                          ),
                        ),
                        child: Text(
                          '取消',
                          style: TextStyle(color: theme.textPrimary),
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: TextButton(
                        onPressed: () {
                          final scriptProvider = context.read<ScriptProvider>();
                          if (scriptProvider.isExecuting) {
                            final messenger = ScaffoldMessenger.of(context);
                            Navigator.pop(context);
                            messenger
                              ..clearSnackBars()
                              ..showSnackBar(
                                const SnackBar(
                                  content: Text('脚本正在运行或暂停中，请先停止后再修改设置'),
                                  duration: Duration(seconds: 2),
                                ),
                              );
                            return;
                          }
                          final delay =
                              int.tryParse(_delayController.text) ?? 1000;
                          final loopCount =
                              int.tryParse(_loopCountController.text) ?? 1;

                          TimeUnit unit;
                          if (_timeUnit == '毫秒') {
                            unit = TimeUnit.milliseconds;
                          } else if (_timeUnit == '秒') {
                            unit = TimeUnit.seconds;
                          } else {
                            unit = TimeUnit.minutes;
                          }

                          scriptProvider.setExecutionMode(_executionMode);
                          scriptProvider.setDelayTimeUnit(unit);
                          scriptProvider
                              .setExecutionDelay(delay * unit.multiplier);
                          scriptProvider.setLoopCount(loopCount);

                          Navigator.pop(context);
                        },
                        style: TextButton.styleFrom(
                          backgroundColor: theme.accent,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                        child: const Text(
                          '确定',
                          style: TextStyle(
                              color: Colors.white, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
