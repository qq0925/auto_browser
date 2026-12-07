import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';

import '../providers/browser_provider.dart';
import '../services/download_service.dart';
import '../services/long_screenshot_service.dart';

/// 网页长截图进度采集与预览保存弹窗
class LongScreenshotDialog {
  LongScreenshotDialog._();

  /// 一站式触发当前标签页长截图：先展示滚动采集进度，完成后自动切入预览与保存/分享弹窗
  static Future<void> captureAndShow(
    BuildContext context, {
    required InAppWebViewController controller,
    String? pageTitle,
  }) async {
    final isDarkMode = context.read<BrowserProvider>().isDarkMode;
    final frameCountNotifier = ValueNotifier<int>(0);
    final heightNotifier = ValueNotifier<int>(0);
    bool cancelled = false;
    bool finishEarly = false;
    bool progressClosed = false;

    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);

    // 弹出滚动采集进度弹窗
    unawaitedShowDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        final bgColor = isDarkMode ? const Color(0xFF22252B) : Colors.white;
        final textColor = isDarkMode ? Colors.white : Colors.black87;
        final subColor = isDarkMode ? Colors.white70 : Colors.black54;

        return Dialog(
          backgroundColor: bgColor,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 34,
                  height: 34,
                  child: CircularProgressIndicator(strokeWidth: 3),
                ),
                const SizedBox(height: 16),
                Text(
                  '正在生成网页长截图...',
                  style: TextStyle(
                    color: textColor,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                ValueListenableBuilder<int>(
                  valueListenable: frameCountNotifier,
                  builder: (_, frames, __) {
                    return ValueListenableBuilder<int>(
                      valueListenable: heightNotifier,
                      builder: (_, heightPx, __) {
                        final status = frames == 0
                            ? '正在检测页面高度...'
                            : '已采集第 $frames 屏 · 约 $heightPx px';
                        return Text(
                          status,
                          style: TextStyle(color: subColor, fontSize: 13),
                        );
                      },
                    );
                  },
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () {
                        cancelled = true;
                        if (!progressClosed && dialogCtx.mounted) {
                          progressClosed = true;
                          Navigator.pop(dialogCtx);
                        }
                      },
                      child: Text('取消', style: TextStyle(color: subColor)),
                    ),
                    const SizedBox(width: 8),
                    ValueListenableBuilder<int>(
                      valueListenable: frameCountNotifier,
                      builder: (_, frames, __) {
                        return ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.blueAccent,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          onPressed: frames > 0
                              ? () {
                                  finishEarly = true;
                                }
                              : null,
                          child: const Text('提前生成'),
                        );
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );

    LongScreenshotResult? result;
    try {
      result = await LongScreenshotService.captureWebPage(
        controller,
        isDarkMode: isDarkMode,
        onProgress: (frames, heightPx) {
          frameCountNotifier.value = frames;
          heightNotifier.value = heightPx;
        },
        shouldCancel: () => cancelled,
        shouldFinishEarly: () => finishEarly,
      );
    } finally {
      if (!progressClosed && navigator.mounted) {
        progressClosed = true;
        navigator.pop();
      }
      frameCountNotifier.dispose();
      heightNotifier.dispose();
    }

    if (cancelled || !context.mounted) return;
    if (result == null) {
      messenger.showSnackBar(
        const SnackBar(content: Text('长截图生成失败，请确认页面已加载完成')),
      );
      return;
    }

    // 弹出可滚动预览与保存/分享弹窗
    await showDialog<void>(
      context: context,
      builder: (_) => _LongScreenshotPreviewDialog(
        result: result!,
        pageTitle: pageTitle,
        isDarkMode: isDarkMode,
      ),
    );
  }
}

void unawaitedShowDialog({
  required BuildContext context,
  required bool barrierDismissible,
  required WidgetBuilder builder,
}) {
  showDialog<void>(
    context: context,
    barrierDismissible: barrierDismissible,
    builder: builder,
  );
}

class _LongScreenshotPreviewDialog extends StatefulWidget {
  final LongScreenshotResult result;
  final String? pageTitle;
  final bool isDarkMode;

  const _LongScreenshotPreviewDialog({
    required this.result,
    required this.pageTitle,
    required this.isDarkMode,
  });

  @override
  State<_LongScreenshotPreviewDialog> createState() =>
      _LongScreenshotPreviewDialogState();
}

class _LongScreenshotPreviewDialogState
    extends State<_LongScreenshotPreviewDialog> {
  final ScrollController _previewScrollController = ScrollController();
  bool _isSaving = false;
  bool _isSharing = false;
  String? _savedPath;
  bool _savedToGallery = false;

  @override
  void dispose() {
    _previewScrollController.dispose();
    super.dispose();
  }

  Future<void> _handleSave() async {
    if (_isSaving) return;
    setState(() => _isSaving = true);
    final res = await LongScreenshotService.saveScreenshot(
      widget.result.pngBytes,
      pageTitle: widget.pageTitle,
    );
    if (!mounted) return;
    setState(() {
      _isSaving = false;
      if (res.success) {
        _savedPath = res.filePath;
        _savedToGallery = res.savedToGallery;
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(res.message),
        duration: const Duration(seconds: 3),
        action: (!res.savedToGallery && res.filePath != null)
            ? SnackBarAction(
                label: Platform.isWindows ? '打开文件' : '查看',
                onPressed: () {
                  DownloadService.openFile(
                    BrowserProvider.navigatorKey.currentContext,
                    res.filePath!,
                  );
                },
              )
            : null,
      ),
    );
  }

  Future<void> _handleShare() async {
    if (_isSharing) return;
    setState(() => _isSharing = true);
    try {
      final sharePath = _savedPath != null && File(_savedPath!).existsSync()
          ? _savedPath!
          : await LongScreenshotService.writeTempPng(
              widget.result.pngBytes,
              fileName: LongScreenshotService.buildFileName(
                  pageTitle: widget.pageTitle),
            );
      await DownloadService.shareFile(sharePath);
    } finally {
      if (mounted) {
        setState(() => _isSharing = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final bgColor =
        widget.isDarkMode ? const Color(0xFF1F2228) : Colors.white;
    final headerBg =
        widget.isDarkMode ? const Color(0xFF282C34) : const Color(0xFFF5F6F8);
    final textColor = widget.isDarkMode ? Colors.white : Colors.black87;
    final subColor = widget.isDarkMode ? Colors.white60 : Colors.black54;
    final borderColor =
        widget.isDarkMode ? Colors.white12 : Colors.black12;

    return Dialog(
      backgroundColor: bgColor,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 520,
          maxHeight: MediaQuery.sizeOf(context).height * 0.86,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 顶部信息栏
            Container(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
              decoration: BoxDecoration(
                color: headerBg,
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(16)),
                border: Border(bottom: BorderSide(color: borderColor)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.screenshot_outlined,
                      color: Colors.blueAccent, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '网页长截图预览',
                          style: TextStyle(
                            color: textColor,
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          '${widget.result.width} × ${widget.result.height} px · ${widget.result.formattedSize} · 共 ${widget.result.frameCount} 屏拼接',
                          style: TextStyle(color: subColor, fontSize: 11.5),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close, color: subColor, size: 20),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),

            // 可滚动高保真长图预览区（使用实底纸面容器 + 顺滑滚动条，避免手势冲突与透明发黑）
            Flexible(
              child: Container(
                width: double.infinity,
                color: widget.isDarkMode
                    ? const Color(0xFF14161A)
                    : const Color(0xFFEAECEF),
                child: Scrollbar(
                  controller: _previewScrollController,
                  thumbVisibility: true,
                  child: ScrollConfiguration(
                    behavior: ScrollConfiguration.of(context)
                        .copyWith(scrollbars: false),
                    child: SingleChildScrollView(
                      controller: _previewScrollController,
                      padding: const EdgeInsets.all(12),
                    child: Center(
                      child: Container(
                        width: double.infinity,
                        decoration: BoxDecoration(
                          color: widget.isDarkMode
                              ? const Color(0xFF121212)
                              : Colors.white,
                          borderRadius: BorderRadius.circular(6),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.22),
                              blurRadius: 12,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: Image.memory(
                            widget.result.pngBytes,
                            width: double.infinity,
                            fit: BoxFit.fitWidth,
                            filterQuality: FilterQuality.high,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

            // 底部保存与分享按钮栏
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: headerBg,
                borderRadius:
                    const BorderRadius.vertical(bottom: Radius.circular(16)),
                border: Border(top: BorderSide(color: borderColor)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _isSharing ? null : _handleShare,
                      icon: _isSharing
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.share_outlined, size: 18),
                      label: const Text('分享图片'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: textColor,
                        side: BorderSide(color: borderColor),
                        padding: const EdgeInsets.symmetric(vertical: 11),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: ElevatedButton.icon(
                      onPressed: _isSaving ? null : _handleSave,
                      icon: _isSaving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Icon(
                              _savedPath != null
                                  ? Icons.check_circle_outline
                                  : Icons.save_alt_rounded,
                              size: 18,
                            ),
                      label: Text(
                        _savedPath != null
                            ? (_savedToGallery ? '已存至相册' : '已保存')
                            : (!kIsWeb &&
                                    (Platform.isAndroid || Platform.isIOS))
                                ? '保存到相册'
                                : '保存图片',
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _savedPath != null
                            ? Colors.green
                            : Colors.blueAccent,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 11),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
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
