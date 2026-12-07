import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../providers/browser_provider.dart';
import '../theme/app_dialog_theme.dart';

class AutoRefreshDialog extends StatefulWidget {
  final Function(int interval, int count) onConfirm;

  const AutoRefreshDialog({super.key, required this.onConfirm});

  @override
  State<AutoRefreshDialog> createState() => _AutoRefreshDialogState();
}

class _AutoRefreshDialogState extends State<AutoRefreshDialog> {
  final TextEditingController _intervalController =
      TextEditingController(text: '1');
  final TextEditingController _countController =
      TextEditingController(text: '0');
  String _unit = '秒';

  @override
  void dispose() {
    _intervalController.dispose();
    _countController.dispose();
    super.dispose();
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
      child: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            theme.buildHeader(
              context,
              title: '自动刷新',
              icon: Icons.autorenew_rounded,
              iconColor: theme.accent,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      SizedBox(
                        width: 72,
                        child: Text(
                          '刷新间隔',
                          style: TextStyle(
                              color: theme.textPrimary, fontSize: 14),
                        ),
                      ),
                      Expanded(
                        child: SizedBox(
                          height: 38,
                          child: TextField(
                            controller: _intervalController,
                            style: TextStyle(color: theme.textPrimary),
                            keyboardType: TextInputType.number,
                            inputFormatters: [
                              FilteringTextInputFormatter.digitsOnly
                            ],
                            textAlign: TextAlign.center,
                            decoration: InputDecoration(
                              filled: true,
                              fillColor: theme.inputBg,
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 8),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                    AppDialogTheme.inputRadius),
                                borderSide:
                                    BorderSide(color: theme.borderColor),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                    AppDialogTheme.inputRadius),
                                borderSide:
                                    BorderSide(color: theme.borderColor),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        height: 38,
                        decoration: BoxDecoration(
                          color: theme.cardBg,
                          borderRadius: BorderRadius.circular(
                              AppDialogTheme.inputRadius),
                          border: Border.all(color: theme.borderColor),
                        ),
                        child: PopupMenuButton<String>(
                          initialValue: _unit,
                          onSelected: (String value) {
                            setState(() => _unit = value);
                          },
                          itemBuilder: (BuildContext context) => const [
                            PopupMenuItem<String>(
                                value: '毫秒', child: Text('毫秒')),
                            PopupMenuItem<String>(value: '秒', child: Text('秒')),
                            PopupMenuItem<String>(
                                value: '分钟', child: Text('分钟')),
                          ],
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            child: Center(
                              child: Text(
                                _unit,
                                style: TextStyle(color: theme.textPrimary),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      SizedBox(
                        width: 72,
                        child: Text(
                          '刷新次数',
                          style: TextStyle(
                              color: theme.textPrimary, fontSize: 14),
                        ),
                      ),
                      Expanded(
                        child: SizedBox(
                          height: 38,
                          child: TextField(
                            controller: _countController,
                            style: TextStyle(color: theme.textPrimary),
                            keyboardType: TextInputType.number,
                            inputFormatters: [
                              FilteringTextInputFormatter.digitsOnly
                            ],
                            textAlign: TextAlign.center,
                            decoration: InputDecoration(
                              filled: true,
                              fillColor: theme.inputBg,
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 8),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                    AppDialogTheme.inputRadius),
                                borderSide:
                                    BorderSide(color: theme.borderColor),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(
                                    AppDialogTheme.inputRadius),
                                borderSide:
                                    BorderSide(color: theme.borderColor),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 72, top: 6),
                    child: Text(
                      '请输入刷新次数，0为无限次',
                      style:
                          TextStyle(color: theme.textSecondary, fontSize: 12),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('取消'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: theme.accent,
                            foregroundColor: Colors.white,
                          ),
                          onPressed: () {
                            final interval =
                                int.tryParse(_intervalController.text) ?? 1;
                            final count =
                                int.tryParse(_countController.text) ?? 0;

                            int intervalSeconds = interval;
                            if (_unit == '毫秒') {
                              intervalSeconds = (interval / 1000).round();
                            } else if (_unit == '分钟') {
                              intervalSeconds = interval * 60;
                            }
                            if (intervalSeconds < 1) {
                              intervalSeconds = 1;
                            }

                            widget.onConfirm(intervalSeconds, count);
                            Navigator.pop(context);
                          },
                          child: const Text('确定'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
