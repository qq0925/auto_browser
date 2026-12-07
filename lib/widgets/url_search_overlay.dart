import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/browser_data.dart';
import '../providers/browser_provider.dart';
import '../utils/welcome_manager.dart';

/// 网址输入与搜索全屏浮层（含最近 10 条历史记录快捷访问）
class UrlSearchOverlay extends StatefulWidget {
  final String initialUrl;
  final Function(String) onSubmitted;

  const UrlSearchOverlay({
    super.key,
    required this.initialUrl,
    required this.onSubmitted,
  });

  @override
  State<UrlSearchOverlay> createState() => _UrlSearchOverlayState();
}

class _UrlSearchOverlayState extends State<UrlSearchOverlay> {
  late final TextEditingController _controller;
  final FocusNode _focusNode = FocusNode();
  bool _hasEdited = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialUrl);
    _controller.addListener(_onTextChanged);

    // 打开时自动聚焦并全选当前地址，方便直接替换输入
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusNode.requestFocus();
      if (_controller.text.isNotEmpty) {
        _controller.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _controller.text.length,
        );
      }
    });
  }

  void _onTextChanged() {
    if (!mounted) return;
    final edited = _controller.text != widget.initialUrl;
    if (edited && !_hasEdited) {
      _hasEdited = true;
    } else if (_controller.text.isEmpty && _hasEdited) {
      // 清空内容后恢复展示全量最近 10 条历史
      _hasEdited = false;
    }
    setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onTextChanged);
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// 提取最近去重历史记录（最多 10 条，支持按关键词实时筛选）
  List<HistoryItem> _buildRecentHistory(List<HistoryItem> allHistory) {
    final seenUrls = <String>{};
    final uniqueItems = <HistoryItem>[];
    for (final item in allHistory) {
      final rawUrl = item.url.trim();
      if (rawUrl.isEmpty ||
          rawUrl.startsWith('file:///') ||
          WelcomeManager.isWelcomeUrl(rawUrl)) {
        continue;
      }
      if (seenUrls.add(item.url)) {
        uniqueItems.add(item);
      }
    }

    final query = _controller.text.trim().toLowerCase();
    final shouldFilter = _hasEdited && query.isNotEmpty;
    if (!shouldFilter) {
      return uniqueItems.take(10).toList();
    }

    return uniqueItems
        .where((item) =>
            item.title.toLowerCase().contains(query) ||
            item.url.toLowerCase().contains(query))
        .take(10)
        .toList();
  }

  void _submitUrl(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return;
    widget.onSubmitted(trimmed);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final isDarkMode =
        context.select<BrowserProvider, bool>((p) => p.isDarkMode);
    final history = context
        .select<BrowserProvider, List<HistoryItem>>((p) => p.history);
    final recentItems = _buildRecentHistory(history);

    final bodyBg = isDarkMode ? const Color(0xFF16181D) : const Color(0xFFF7F8FA);
    final appBarBg = isDarkMode ? const Color(0xFF22252B) : Colors.white;
    final inputBg =
        isDarkMode ? const Color(0xFF2F333B) : const Color(0xFFEEF1F5);
    final inputBorder =
        isDarkMode ? Colors.white12 : Colors.black.withValues(alpha: 0.08);
    final primaryText = isDarkMode ? Colors.white : Colors.black87;
    final secondaryText = isDarkMode ? Colors.white60 : Colors.black54;
    final cardBg = isDarkMode ? const Color(0xFF1F2228) : Colors.white;
    final dividerColor =
        isDarkMode ? Colors.white10 : Colors.black.withValues(alpha: 0.06);

    final isFiltering = _hasEdited && _controller.text.trim().isNotEmpty;

    return Scaffold(
      backgroundColor: bodyBg,
      appBar: AppBar(
        backgroundColor: appBarBg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        toolbarHeight: 56,
        titleSpacing: 12,
        automaticallyImplyLeading: false,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(height: 1, color: dividerColor),
        ),
        title: Container(
          height: 40,
          decoration: BoxDecoration(
            color: inputBg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: inputBorder),
          ),
          child: Row(
            children: [
              const SizedBox(width: 10),
              Icon(Icons.search, size: 18, color: secondaryText),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _controller,
                  focusNode: _focusNode,
                  style: TextStyle(color: primaryText, fontSize: 14.5),
                  cursorColor:
                      isDarkMode ? Colors.lightBlueAccent : Colors.blue,
                  cursorWidth: 1.8,
                  cursorHeight: 18,
                  cursorRadius: const Radius.circular(1),
                  textAlignVertical: TextAlignVertical.center,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.go,
                  autocorrect: false,
                  enableSuggestions: false,
                  contextMenuBuilder: (context, editableTextState) {
                    final List<ContextMenuButtonItem> buttonItems = [];
                    if (editableTextState.cutEnabled) {
                      buttonItems.add(ContextMenuButtonItem(
                        label: '剪切',
                        onPressed: () {
                          editableTextState
                              .cutSelection(SelectionChangedCause.toolbar);
                        },
                      ));
                    }
                    if (editableTextState.copyEnabled) {
                      buttonItems.add(ContextMenuButtonItem(
                        label: '复制',
                        onPressed: () {
                          editableTextState
                              .copySelection(SelectionChangedCause.toolbar);
                        },
                      ));
                    }
                    if (editableTextState.pasteEnabled) {
                      buttonItems.add(ContextMenuButtonItem(
                        label: '粘贴',
                        onPressed: () {
                          editableTextState
                              .pasteText(SelectionChangedCause.toolbar);
                        },
                      ));
                    }
                    if (editableTextState.selectAllEnabled) {
                      buttonItems.add(ContextMenuButtonItem(
                        label: '全选',
                        onPressed: () {
                          editableTextState
                              .selectAll(SelectionChangedCause.toolbar);
                        },
                      ));
                    }
                    return AdaptiveTextSelectionToolbar.buttonItems(
                      anchors: editableTextState.contextMenuAnchors,
                      buttonItems: buttonItems,
                    );
                  },
                  decoration: InputDecoration(
                    hintText: '输入网址或搜索...',
                    hintStyle: TextStyle(color: secondaryText, fontSize: 14),
                    border: InputBorder.none,
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                  ),
                  onSubmitted: _submitUrl,
                ),
              ),
              if (_controller.text.isNotEmpty)
                IconButton(
                  tooltip: '清空输入',
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 32, minHeight: 32),
                  icon: Icon(Icons.close_rounded,
                      size: 17, color: secondaryText),
                  onPressed: () {
                    _controller.clear();
                    _focusNode.requestFocus();
                  },
                )
              else
                const SizedBox(width: 8),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(
              '取消',
              style: TextStyle(
                color: primaryText,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: Row(
                  children: [
                    Icon(
                      isFiltering ? Icons.manage_search : Icons.history,
                      size: 16,
                      color: secondaryText,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      isFiltering ? '匹配历史记录' : '最近访问',
                      style: TextStyle(
                        color: secondaryText,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Expanded(
                child: recentItems.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              isFiltering
                                  ? Icons.search_off_rounded
                                  : Icons.history_toggle_off_rounded,
                              size: 40,
                              color: secondaryText.withValues(alpha: 0.45),
                            ),
                            const SizedBox(height: 10),
                            Text(
                              isFiltering ? '没有匹配的历史记录' : '暂无最近浏览记录',
                              style: TextStyle(
                                color: secondaryText,
                                fontSize: 13.5,
                              ),
                            ),
                          ],
                        ),
                      )
                    : Container(
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: dividerColor),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: ListView.separated(
                            itemCount: recentItems.length,
                            separatorBuilder: (_, __) => Divider(
                              height: 1,
                              indent: 48,
                              color: dividerColor,
                            ),
                            itemBuilder: (context, index) {
                              final item = recentItems[index];
                              final displayTitle = item.title.trim().isNotEmpty
                                  ? item.title.trim()
                                  : item.url;
                              return InkWell(
                                onTap: () => _submitUrl(item.url),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 10),
                                  child: Row(
                                    children: [
                                      Container(
                                        width: 28,
                                        height: 28,
                                        decoration: BoxDecoration(
                                          color: isDarkMode
                                              ? Colors.white
                                                  .withValues(alpha: 0.06)
                                              : Colors.blue
                                                  .withValues(alpha: 0.08),
                                          borderRadius:
                                              BorderRadius.circular(7),
                                        ),
                                        child: Icon(
                                          Icons.public,
                                          size: 16,
                                          color: isDarkMode
                                              ? Colors.lightBlueAccent
                                              : Colors.blue.shade600,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              displayTitle,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: primaryText,
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w500,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              item.url,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: secondaryText,
                                                fontSize: 11.5,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: '填入搜索框',
                                        padding: EdgeInsets.zero,
                                        constraints: const BoxConstraints(
                                            minWidth: 32, minHeight: 32),
                                        icon: Icon(
                                          Icons.north_west_rounded,
                                          size: 16,
                                          color: secondaryText,
                                        ),
                                        onPressed: () {
                                          _hasEdited = true;
                                          _controller.text = item.url;
                                          _controller.selection =
                                              TextSelection.collapsed(
                                                  offset: item.url.length);
                                          _focusNode.requestFocus();
                                        },
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
