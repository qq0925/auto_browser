import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';
import '../models/browser_tab.dart';
import '../providers/browser_provider.dart';
import '../providers/download_provider.dart';
import '../services/media_sniffer_service.dart';
import '../theme/app_dialog_theme.dart';

/// 页面属性与开发诊断中心（页面源码 / Console 日志 / 视频媒体嗅探）
class PageInfoDialog extends StatefulWidget {
  final String title;
  final String url;
  final InAppWebViewController? controller;
  final BrowserTab? tab;
  final int initialTabIndex;

  const PageInfoDialog({
    super.key,
    required this.title,
    required this.url,
    required this.controller,
    this.tab,
    this.initialTabIndex = 0,
  });

  /// 将浏览器压缩或空格拼接的 outerHTML 格式化为带缩进与换行的可读源码
  static String formatHtmlSource(String raw) {
    final normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
    if (normalized.isEmpty) return '';

    const voidTags = <String>{
      'area',
      'base',
      'br',
      'col',
      'embed',
      'hr',
      'img',
      'input',
      'link',
      'meta',
      'param',
      'source',
      'track',
      'wbr',
    };
    const rawTextTags = <String>{'script', 'style', 'pre', 'textarea'};
    const inlineTags = <String>{
      'a',
      'abbr',
      'b',
      'bdi',
      'bdo',
      'cite',
      'code',
      'del',
      'em',
      'i',
      'ins',
      'kbd',
      'label',
      'mark',
      'q',
      's',
      'samp',
      'small',
      'span',
      'strong',
      'sub',
      'sup',
      'time',
      'title',
      'u',
      'var',
    };

    // 将标签与文本拆分，保留 script/style/pre/textarea 内部原始内容
    final tokenRegex = RegExp(
      r'<!--[\s\S]*?-->|<!DOCTYPE[^>]*>|<[^>]+>|[^<]+',
      caseSensitive: false,
    );
    final rawTokens =
        tokenRegex.allMatches(normalized).map((m) => m.group(0)!).toList();

    final buffer = StringBuffer();
    int indent = 0;
    String? rawBlockTag;

    void writeLine(int level, String text) {
      if (text.isEmpty) return;
      if (buffer.isNotEmpty) buffer.writeln();
      buffer.write('  ' * level);
      buffer.write(text);
    }

    for (int i = 0; i < rawTokens.length; i++) {
      final token = rawTokens[i];

      // 处于 <script> / <style> / <pre> 等内部文本块中，直至闭合标签才恢复缩进解析
      if (rawBlockTag != null) {
        final closeMatch = RegExp(
          '^<\\s*/\\s*${RegExp.escape(rawBlockTag)}\\s*>\$',
          caseSensitive: false,
        );
        if (closeMatch.hasMatch(token.trim())) {
          indent = (indent - 1).clamp(0, 30);
          writeLine(indent, token.trim());
          rawBlockTag = null;
        } else {
          final inner = token.trim();
          if (inner.isNotEmpty) {
            writeLine(indent, inner);
          }
        }
        continue;
      }

      if (!token.startsWith('<')) {
        final collapsed = token.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (collapsed.isNotEmpty) {
          writeLine(indent, collapsed);
        }
        continue;
      }

      final trimmed = token.trim();
      if (trimmed.startsWith('<!--') ||
          trimmed.toUpperCase().startsWith('<!DOCTYPE')) {
        writeLine(indent, trimmed);
        continue;
      }

      // 闭合标签
      if (trimmed.startsWith('</')) {
        indent = (indent - 1).clamp(0, 30);
        writeLine(indent, trimmed);
        continue;
      }

      final nameMatch = RegExp(r'^<\s*([a-zA-Z0-9:-]+)').firstMatch(trimmed);
      final tagName = nameMatch?.group(1)?.toLowerCase() ?? '';
      final isSelfClosing =
          trimmed.endsWith('/>') || voidTags.contains(tagName);

      // 短内联成对标签（如 <title>登录 - 帝皇</title> 或 <script src="..."></script>）保持单行紧凑展示
      if (!isSelfClosing && i + 1 < rawTokens.length) {
        final next = rawTokens[i + 1];
        if (next.trim().toLowerCase() == '</$tagName>') {
          writeLine(indent, '$trimmed${next.trim()}');
          i++;
          continue;
        }
        if (i + 2 < rawTokens.length &&
            !next.startsWith('<') &&
            rawTokens[i + 2].trim().toLowerCase() == '</$tagName>') {
          final textContent = next.replaceAll(RegExp(r'\s+'), ' ').trim();
          if (textContent.length <= 80 &&
              (inlineTags.contains(tagName) ||
                  rawTextTags.contains(tagName) ||
                  tagName.startsWith('h') ||
                  tagName == 'button' ||
                  tagName == 'option' ||
                  tagName == 'p' ||
                  tagName == 'li' ||
                  tagName == 'td' ||
                  tagName == 'th' ||
                  tagName == 'span')) {
            writeLine(indent, '$trimmed$textContent${rawTokens[i + 2].trim()}');
            i += 2;
            continue;
          }
        }
      }

      writeLine(indent, trimmed);
      if (!isSelfClosing) {
        indent++;
        if (rawTextTags.contains(tagName)) {
          rawBlockTag = tagName;
        }
      }
    }
    return buffer.toString();
  }

  @override
  State<PageInfoDialog> createState() => _PageInfoDialogState();
}

class _PageInfoDialogState extends State<PageInfoDialog>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  String _pageSource = '加载中...';
  final TextEditingController _sourceController = TextEditingController();
  bool _isLoadingSource = true;
  bool _onlyErrors = false;
  bool _isScanningMedia = false;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: 3,
      vsync: this,
      initialIndex: widget.initialTabIndex.clamp(0, 2),
    );
    _loadPageSource();
  }

  @override
  void dispose() {
    _tabController.dispose();
    _sourceController.dispose();
    super.dispose();
  }

  bool? _tryWatchDarkMode(BuildContext context) {
    try {
      return Provider.of<BrowserProvider>(context, listen: true).isDarkMode;
    } catch (_) {
      return null;
    }
  }

  DownloadProvider? _tryReadDownloadProvider(BuildContext context) {
    try {
      return Provider.of<DownloadProvider>(context, listen: false);
    } catch (_) {
      return null;
    }
  }

  Future<void> _loadPageSource() async {
    if (widget.controller == null) {
      if (mounted) {
        setState(() {
          _pageSource = '当前标签页暂无活跃 WebView 实例';
          _sourceController.text = _pageSource;
          _isLoadingSource = false;
        });
      }
      return;
    }
    setState(() => _isLoadingSource = true);
    try {
      final Object? result = await widget.controller
          ?.evaluateJavascript(source: "document.documentElement.outerHTML");

      String source = result?.toString() ?? '';
      if (source.startsWith('"') && source.endsWith('"') && source.length >= 2) {
        try {
          final decoded = jsonDecode(source);
          if (decoded is String) {
            source = decoded;
          }
        } catch (_) {
          source = source
              .substring(1, source.length - 1)
              .replaceAll('\\"', '"')
              .replaceAll('\\n', '\n')
              .replaceAll('\\t', '\t');
        }
      }
      final formatted = PageInfoDialog.formatHtmlSource(source);

      if (mounted) {
        setState(() {
          _pageSource = formatted;
          _sourceController.text = formatted;
          _isLoadingSource = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _pageSource = '无法获取页面源码: $e';
          _sourceController.text = _pageSource;
          _isLoadingSource = false;
        });
      }
    }
  }

  Future<void> _copyToClipboard(String text, {String tip = '已复制到剪贴板'}) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tip), duration: const Duration(seconds: 1)),
      );
    }
  }

  Future<void> _applySource() async {
    try {
      final newSource = _sourceController.text;
      final jsonSource = jsonEncode(newSource);

      await widget.controller?.evaluateJavascript(source: '''
        (function() {
          document.open();
          document.write($jsonSource);
          document.close();
        })();
      ''');

      if (mounted) {
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('页面源码已更新'),
            duration: Duration(seconds: 1),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('应用源码失败: $e')),
        );
      }
    }
  }

  Future<void> _rescanMedia() async {
    final controller = widget.controller;
    if (controller == null) return;
    setState(() => _isScanningMedia = true);
    try {
      await controller.evaluateJavascript(
          source: MediaSnifferService.mediaSnifferJs);
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 250));
    if (mounted) {
      setState(() => _isScanningMedia = false);
    }
  }

  Future<void> _downloadMediaUrl(String url) async {
    if (url.startsWith('blob:')) {
      await _copyToClipboard(url, tip: 'Blob 流地址不支持直接下载，已复制链接');
      return;
    }
    final dp = _tryReadDownloadProvider(context);
    if (dp == null) {
      await _copyToClipboard(url, tip: '已复制媒体下载链接');
      return;
    }
    try {
      await dp.addTask(url: url);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('已添加到下载任务队列'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('创建下载任务失败: $e')),
        );
      }
    }
  }

  String _formatTime(DateTime t) {
    final h = t.hour.toString().padLeft(2, '0');
    final m = t.minute.toString().padLeft(2, '0');
    final s = t.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final theme = AppDialogTheme.of(
      context,
      isDarkOverride: _tryWatchDarkMode(context),
    );
    final logs = widget.tab?.consoleLogs ?? const [];
    final mediaUrls = widget.tab?.detectedMediaUrls ?? const [];

    return Scaffold(
      backgroundColor: theme.surfaceBg,
      appBar: AppBar(
        backgroundColor: theme.headerBg,
        foregroundColor: theme.textPrimary,
        leading: IconButton(
          icon: Icon(Icons.arrow_back_ios_new,
              size: 18, color: theme.textPrimary),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '页面信息与诊断',
              style: TextStyle(
                color: theme.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              widget.title.isEmpty ? '当前页面' : widget.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: theme.textSecondary, fontSize: 11),
            ),
          ],
        ),
        elevation: 0,
        bottom: TabBar(
          controller: _tabController,
          labelColor: theme.accent,
          unselectedLabelColor: theme.textSecondary,
          indicatorColor: theme.accent,
          labelPadding: const EdgeInsets.symmetric(horizontal: 4),
          tabs: [
            const Tab(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('页面源码'),
              ),
            ),
            Tab(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('Console 日志 (${logs.length})'),
              ),
            ),
            Tab(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('视频嗅探 (${mediaUrls.length})'),
              ),
            ),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildSourceTab(theme),
          _buildConsoleTab(theme, logs),
          _buildMediaTab(theme, mediaUrls),
        ],
      ),
    );
  }

  Widget _buildSourceTab(AppDialogTheme theme) {
    final displayUrl =
        (widget.url.endsWith('welcome.html') || widget.url.startsWith('file://'))
            ? 'welcome.html'
            : widget.url;

    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.cardBg,
              borderRadius: BorderRadius.circular(AppDialogTheme.cardRadius),
              border: Border.all(color: theme.borderColor),
            ),
            child: Column(
              children: [
                _buildInfoRow(theme, '名称', widget.title),
                Divider(height: 16, color: theme.borderColor),
                _buildInfoRow(theme, '地址', displayUrl),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'HTML 源码编辑器',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _buildActionButton(
                    theme,
                    icon: Icons.auto_fix_high,
                    label: '格式化',
                    onPressed: () {
                      setState(() {
                        _sourceController.text =
                            PageInfoDialog.formatHtmlSource(
                          _sourceController.text,
                        );
                      });
                    },
                  ),
                  _buildActionButton(
                    theme,
                    icon: Icons.refresh,
                    label: '刷新',
                    onPressed: _loadPageSource,
                  ),
                  _buildActionButton(
                    theme,
                    icon: Icons.copy,
                    label: '复制',
                    onPressed: () => _copyToClipboard(_sourceController.text),
                  ),
                  _buildActionButton(
                    theme,
                    icon: Icons.check,
                    label: '应用',
                    isPrimary: true,
                    onPressed: _applySource,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: theme.inputBg,
                borderRadius: BorderRadius.circular(AppDialogTheme.inputRadius),
                border: Border.all(color: theme.borderColor),
              ),
              child: _isLoadingSource
                  ? const Center(child: CircularProgressIndicator())
                  : TextField(
                      controller: _sourceController,
                      maxLines: null,
                      expands: true,
                        textAlignVertical: TextAlignVertical.top,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          height: 1.5,
                          color: theme.textPrimary,
                        ),
                        decoration: const InputDecoration(
                          border: InputBorder.none,
                          contentPadding: EdgeInsets.all(10),
                        ),
                      ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConsoleTab(
    AppDialogTheme theme,
    List<({DateTime time, String level, String message})> allLogs,
  ) {
    final filtered = _onlyErrors
        ? allLogs
            .where((e) =>
                e.level.toUpperCase().contains('ERR') ||
                e.level.toUpperCase().contains('WARN'))
            .toList()
        : allLogs;

    return Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: theme.headerBg,
            border: Border(bottom: BorderSide(color: theme.borderColor)),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilterChip(
                label: const Text('仅看错误/警告', style: TextStyle(fontSize: 12)),
                selected: _onlyErrors,
                onSelected: (v) => setState(() => _onlyErrors = v),
              ),
              Wrap(
                spacing: 4,
                children: [
                  TextButton.icon(
                    onPressed: () => setState(() {}),
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('刷新', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton.icon(
                    onPressed: filtered.isEmpty
                        ? null
                        : () {
                            final dump = filtered
                                .map((e) =>
                                    '[${_formatTime(e.time)}][${e.level}] ${e.message}')
                                .join('\n');
                            _copyToClipboard(dump, tip: '已复制 Console 日志');
                          },
                    icon: const Icon(Icons.copy_all, size: 16),
                    label: const Text('复制日志', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton.icon(
                    onPressed: widget.tab == null || allLogs.isEmpty
                        ? null
                        : () {
                            setState(() {
                              widget.tab!.consoleLogs.clear();
                            });
                          },
                    icon: const Icon(Icons.delete_outline,
                        size: 16, color: Colors.redAccent),
                    label: const Text('清空',
                        style:
                            TextStyle(fontSize: 12, color: Colors.redAccent)),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Text(
                    '暂无 Console 输出日志\n网页执行 JavaScript 时的日志与报错将自动记录于此',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: theme.textSecondary, fontSize: 13),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: filtered.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (context, index) {
                    final item = filtered[filtered.length - 1 - index];
                    final lv = item.level.toUpperCase();
                    final Color badgeColor = lv.contains('ERR')
                        ? Colors.redAccent
                        : (lv.contains('WARN')
                            ? Colors.orangeAccent
                            : theme.accent);
                    return Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: theme.cardBg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                            color: badgeColor.withValues(alpha: 0.28)),
                      ),
                      child: InkWell(
                        onTap: () => _copyToClipboard(item.message),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    color: badgeColor.withValues(alpha: 0.16),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    lv,
                                    style: TextStyle(
                                      color: badgeColor,
                                      fontSize: 10,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  _formatTime(item.time),
                                  style: TextStyle(
                                      color: theme.textSecondary, fontSize: 11),
                                ),
                                const Spacer(),
                                Icon(Icons.copy,
                                    size: 13, color: theme.textSecondary),
                              ],
                            ),
                            const SizedBox(height: 5),
                            SelectableText(
                              item.message,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                color: theme.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildMediaTab(AppDialogTheme theme, List<String> mediaUrls) {
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: theme.headerBg,
            border: Border(bottom: BorderSide(color: theme.borderColor)),
          ),
          child: Row(
            children: [
              Icon(Icons.radar, size: 16, color: theme.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '自动嗅探 .mp4 / .m3u8 / .mpd / .mp3 等音视频流',
                  style: TextStyle(color: theme.textSecondary, fontSize: 12),
                ),
              ),
              TextButton.icon(
                onPressed: _isScanningMedia ? null : _rescanMedia,
                icon: _isScanningMedia
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh, size: 16),
                label: const Text('重新扫描', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
        Expanded(
          child: mediaUrls.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.video_library_outlined,
                          size: 40,
                          color: theme.textSecondary.withValues(alpha: 0.6)),
                      const SizedBox(height: 10),
                      Text(
                        '暂未嗅探到音视频资源\n播放网页视频或点击“重新扫描”以捕获流地址',
                        textAlign: TextAlign.center,
                        style:
                            TextStyle(color: theme.textSecondary, fontSize: 13),
                      ),
                    ],
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: mediaUrls.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final url = mediaUrls[index];
                    final isBlob = url.startsWith('blob:');
                    return Container(
                      padding: const EdgeInsets.all(11),
                      decoration: BoxDecoration(
                        color: theme.cardBg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: theme.borderColor),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                isBlob
                                    ? Icons.stream
                                    : Icons.play_circle_outline,
                                size: 16,
                                color: isBlob
                                    ? Colors.orangeAccent
                                    : Colors.greenAccent.shade700,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                isBlob ? 'MSE Blob 流' : '直链媒体流',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.bold,
                                  color: theme.textPrimary,
                                ),
                              ),
                              const Spacer(),
                              TextButton.icon(
                                onPressed: () => _copyToClipboard(url),
                                icon: const Icon(Icons.copy, size: 14),
                                label: const Text('复制',
                                    style: TextStyle(fontSize: 12)),
                              ),
                              const SizedBox(width: 4),
                              ElevatedButton.icon(
                                onPressed: () => _downloadMediaUrl(url),
                                icon: Icon(
                                    isBlob ? Icons.link : Icons.download,
                                    size: 14),
                                label: Text(isBlob ? '复制流' : '下载',
                                    style: const TextStyle(fontSize: 12)),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: theme.accent,
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 6),
                                  minimumSize: Size.zero,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          SelectableText(
                            url,
                            maxLines: 3,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              color: theme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildInfoRow(AppDialogTheme theme, String label, String content) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 42,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: theme.textPrimary,
            ),
          ),
        ),
        Expanded(
          child: Text(
            content,
            style: TextStyle(fontSize: 12.5, color: theme.textSecondary),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 8),
        _buildActionButton(
          theme,
          icon: Icons.copy,
          label: '复制',
          onPressed: () => _copyToClipboard(content),
        ),
      ],
    );
  }

  Widget _buildActionButton(
    AppDialogTheme theme, {
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    bool isPrimary = false,
  }) {
    return SizedBox(
      height: 30,
      child: ElevatedButton.icon(
        onPressed: onPressed,
        icon: Icon(
          icon,
          size: 14,
          color: isPrimary ? Colors.white : theme.textPrimary,
        ),
        label: Text(label, style: const TextStyle(fontSize: 12)),
        style: ElevatedButton.styleFrom(
          backgroundColor: isPrimary ? theme.accent : theme.cardBg,
          foregroundColor: isPrimary ? Colors.white : theme.textPrimary,
          iconColor: isPrimary ? Colors.white : theme.textPrimary,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: isPrimary
                ? BorderSide.none
                : BorderSide(color: theme.borderColor),
          ),
          elevation: 0,
        ),
      ),
    );
  }
}
