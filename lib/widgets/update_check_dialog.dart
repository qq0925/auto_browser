import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/browser_provider.dart';
import '../providers/download_provider.dart';
import '../services/app_update_service.dart';
import '../theme/app_dialog_theme.dart';
import 'download_manager_dialog.dart';

/// 应用新版本提示与一键调用内置下载器更新弹窗
class UpdateCheckDialog extends StatelessWidget {
  final AppUpdateCheckResult checkResult;

  const UpdateCheckDialog({
    super.key,
    required this.checkResult,
  });

  static Future<void> show(
    BuildContext context,
    AppUpdateCheckResult checkResult,
  ) {
    return showDialog<void>(
      context: context,
      barrierDismissible: !checkResult.info.forceUpdate,
      builder: (_) => UpdateCheckDialog(checkResult: checkResult),
    );
  }

  bool? _tryWatchDarkMode(BuildContext context) {
    try {
      return Provider.of<BrowserProvider>(context, listen: true).isDarkMode;
    } catch (_) {
      return null;
    }
  }

  Future<void> _startDownload(BuildContext context) async {
    final info = checkResult.info;
    final downloadProvider =
        Provider.of<DownloadProvider>(context, listen: false);
    final navigator = Navigator.of(context);
    final hostContext = navigator.context;
    final messenger = ScaffoldMessenger.maybeOf(hostContext);

    await downloadProvider.addTask(
      url: info.downloadUrl,
      customFileName: info.fileName,
      autoStart: true,
    );

    if (navigator.mounted && !info.forceUpdate) {
      navigator.pop();
    }
    messenger
      ?..clearSnackBars()
      ..showSnackBar(
        const SnackBar(
          content: Text('已调用内置下载器开始下载安装包'),
          duration: Duration(seconds: 2),
        ),
      );
    if (hostContext.mounted) {
      DownloadManagerDialog.show(hostContext);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = AppDialogTheme.of(
      context,
      isDarkOverride: _tryWatchDarkMode(context),
    );
    final info = checkResult.info;

    return PopScope(
      canPop: !info.forceUpdate,
      child: Dialog(
        backgroundColor: theme.surfaceBg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppDialogTheme.dialogRadius),
          side: BorderSide(color: theme.borderColor),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部标题栏（强制更新模式下隐藏关闭按钮，普通更新支持右上角关闭）
              Container(
                padding: const EdgeInsets.fromLTRB(18, 14, 10, 14),
                decoration: BoxDecoration(
                  color: theme.headerBg,
                  borderRadius: const BorderRadius.vertical(
                      top: Radius.circular(AppDialogTheme.dialogRadius)),
                  border: Border(bottom: BorderSide(color: theme.borderColor)),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: theme.accent.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Icon(
                        Icons.system_update_alt_rounded,
                        size: 18,
                        color: theme.accent,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '发现新版本 v${info.latestVersion}',
                            style: TextStyle(
                              color: theme.textPrimary,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '当前 v${checkResult.currentVersion}+${checkResult.currentBuildNumber} → 最新 v${info.latestVersion}+${info.latestBuildNumber}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color: theme.textSecondary, fontSize: 11.5),
                          ),
                        ],
                      ),
                    ),
                    if (!info.forceUpdate)
                      IconButton(
                        icon: Icon(Icons.close,
                            color: theme.textSecondary, size: 20),
                        splashRadius: 20,
                        onPressed: () => Navigator.pop(context),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '更新内容',
                      style: TextStyle(
                        color: theme.textPrimary,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      constraints: const BoxConstraints(maxHeight: 210),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: theme.cardBg,
                        borderRadius:
                            BorderRadius.circular(AppDialogTheme.cardRadius),
                        border: Border.all(color: theme.borderColor),
                      ),
                      child: SingleChildScrollView(
                        child: Text(
                          info.changelog,
                          style: TextStyle(
                            color: theme.textSecondary,
                            fontSize: 13,
                            height: 1.55,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        if (!info.forceUpdate) ...[
                          TextButton(
                            onPressed: () async {
                              await AppUpdateService.ignoreVersion(info);
                              if (context.mounted) {
                                Navigator.pop(context);
                              }
                            },
                            child: Text(
                              '忽略此版本',
                              style: TextStyle(
                                  color: theme.textSecondary, fontSize: 12.5),
                            ),
                          ),
                          const Spacer(),
                          OutlinedButton(
                            onPressed: () => Navigator.pop(context),
                            child: const Text('稍后再说'),
                          ),
                          const SizedBox(width: 8),
                        ] else
                          const Spacer(),
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: theme.accent,
                            foregroundColor: Colors.white,
                            iconColor: Colors.white,
                          ),
                          onPressed: () => _startDownload(context),
                          icon: const Icon(Icons.download_rounded, size: 17),
                          label: const Text('立即下载'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
