import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/browser_data.dart';
import '../providers/browser_provider.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

class BookmarksHistoryDialog extends StatefulWidget {
  const BookmarksHistoryDialog({super.key});

  @override
  State<BookmarksHistoryDialog> createState() => _BookmarksHistoryDialogState();
}

class _BookmarksHistoryDialogState extends State<BookmarksHistoryDialog>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  final TextEditingController _bookmarkSearchController = TextEditingController();
  final TextEditingController _historySearchController = TextEditingController();
  String _bookmarkQuery = '';
  String _historyQuery = '';

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _bookmarkSearchController.dispose();
    _historySearchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDarkMode =
        context.select<BrowserProvider, bool>((p) => p.isDarkMode);
    final backgroundColor = isDarkMode ? const Color(0xFF1E1E1E) : Colors.white;

    return Scaffold(
      backgroundColor: backgroundColor,
      appBar: AppBar(
        backgroundColor: const Color(0xFF333333),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios, color: Colors.white),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: TabBar(
          controller: _tabController,
          indicatorColor: Colors.white,
          labelColor: Colors.white,
          unselectedLabelColor: Colors.grey,
          tabs: const [
            Tab(
              icon: Icon(Icons.star),
              text: '书签',
            ),
            Tab(
              icon: Icon(Icons.history),
              text: '历史',
            ),
          ],
        ),
        actions: [],
      ),
      body: SafeArea(
        bottom: true,
        top: false,
        child: TabBarView(
          controller: _tabController,
          children: [
            _buildBookmarksList(),
            _buildHistoryList(),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () {
          // Show actions menu similar to screenshot
          _showActionsMenu(context);
        },
        backgroundColor: const Color(0xFF333333),
        child: const Icon(Icons.menu, color: Colors.white),
      ),
    );
  }

  /// 按标题或网址过滤列表（忽略大小写）
  List<T> _filterByQuery<T>(
    List<T> items,
    String query,
    String Function(T) getTitle,
    String Function(T) getUrl,
  ) {
    final trimmed = query.trim().toLowerCase();
    if (trimmed.isEmpty) return items;
    return items
        .where((item) =>
            getTitle(item).toLowerCase().contains(trimmed) ||
            getUrl(item).toLowerCase().contains(trimmed))
        .toList();
  }

  /// 构建管理页顶部搜索栏（适配浅色与夜间模式）
  Widget _buildSearchBar({
    required TextEditingController controller,
    required String query,
    required String hintText,
    required bool isDarkMode,
    required ValueChanged<String> onChanged,
  }) {
    final fillColor =
        isDarkMode ? const Color(0xFF2B2B2B) : const Color(0xFFF3F4F6);
    final textColor = isDarkMode ? Colors.white : Colors.black87;
    final hintColor = isDarkMode ? Colors.white54 : Colors.black45;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        style: TextStyle(color: textColor, fontSize: 14),
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: hintText,
          hintStyle: TextStyle(color: hintColor, fontSize: 14),
          prefixIcon: Icon(Icons.search, color: hintColor, size: 20),
          suffixIcon: query.isNotEmpty
              ? IconButton(
                  icon: Icon(Icons.clear, color: hintColor, size: 18),
                  tooltip: '清空搜索',
                  onPressed: () {
                    controller.clear();
                    onChanged('');
                  },
                )
              : null,
          isDense: true,
          filled: true,
          fillColor: fillColor,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide.none,
          ),
        ),
      ),
    );
  }

  /// 包装支持右滑删除（从左向右滑动）的列表项
  Widget _buildSwipeToDeleteItem({
    required Key itemKey,
    required VoidCallback onDismissed,
    required Widget child,
  }) {
    return Dismissible(
      key: itemKey,
      direction: DismissDirection.startToEnd,
      background: Container(
        color: Colors.red.shade600,
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.delete_outline, color: Colors.white),
            SizedBox(width: 8),
            Text(
              '删除',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
      onDismissed: (_) => onDismissed(),
      child: child,
    );
  }

  Widget _buildBookmarksList() {
    return Consumer<BrowserProvider>(
      builder: (context, provider, child) {
        final filteredBookmarks = _filterByQuery<Bookmark>(
          provider.bookmarks,
          _bookmarkQuery,
          (b) => b.title,
          (b) => b.url,
        );
        final textColor =
            provider.isDarkMode ? Colors.white : Colors.black87;
        final subtitleColor =
            provider.isDarkMode ? Colors.white70 : Colors.black54;

        return Column(
          children: [
            _buildSearchBar(
              controller: _bookmarkSearchController,
              query: _bookmarkQuery,
              hintText: '搜索书签名称或网址...',
              isDarkMode: provider.isDarkMode,
              onChanged: (val) => setState(() => _bookmarkQuery = val),
            ),
            Expanded(
              child: provider.bookmarks.isEmpty
                  ? Center(
                      child: Text('暂无书签',
                          style: TextStyle(color: subtitleColor)),
                    )
                  : filteredBookmarks.isEmpty
                      ? Center(
                          child: Text('未找到匹配的书签',
                              style: TextStyle(color: subtitleColor)),
                        )
                      : ListView.separated(
                          itemCount: filteredBookmarks.length,
                          separatorBuilder: (context, index) =>
                              const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final bookmark = filteredBookmarks[index];

                            return _buildSwipeToDeleteItem(
                              itemKey: ObjectKey(bookmark),
                              onDismissed: () {
                                provider.removeBookmark(bookmark);
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('已删除书签'),
                                    duration: Duration(seconds: 1),
                                  ),
                                );
                              },
                              child: ListTile(
              title: Text(bookmark.title,
                  style:
                      TextStyle(color: textColor, fontWeight: FontWeight.bold),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              subtitle: Text(bookmark.url,
                  style: TextStyle(color: subtitleColor),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              onTap: () {
                final targetUrl = BrowserProvider.normalizeUrl(bookmark.url);
                final currentTab = provider.currentTab;
                if (currentTab != null && currentTab.controller != null) {
                  currentTab.url = targetUrl;
                  currentTab.title = bookmark.title;
                  provider.updateTabInfo(
                      provider.currentIndex, targetUrl, bookmark.title);
                  currentTab.controller?.loadUrl(
                      urlRequest: URLRequest(url: WebUri(targetUrl)));
                } else {
                  provider.addTab(
                      initialUrl: targetUrl,
                      initialTitle: bookmark.title,
                      switchToNewTab: true);
                }
                Navigator.of(context).pop();
              },
              onLongPress: () {
                final targetUrl = BrowserProvider.normalizeUrl(bookmark.url);
                showModalBottomSheet(
                  context: context,
                  backgroundColor: const Color(0xFF2C2C2C),
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
                  ),
                  builder: (ctx) => SafeArea(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ListTile(
                          leading: const Icon(Icons.open_in_browser, color: Colors.white),
                          title: const Text('在当前窗口打开', style: TextStyle(color: Colors.white)),
                          onTap: () {
                            Navigator.pop(ctx);
                            final currentTab = provider.currentTab;
                            if (currentTab != null && currentTab.controller != null) {
                              currentTab.url = targetUrl;
                              currentTab.title = bookmark.title;
                              provider.updateTabInfo(
                                  provider.currentIndex, targetUrl, bookmark.title);
                              currentTab.controller?.loadUrl(
                                  urlRequest: URLRequest(url: WebUri(targetUrl)));
                            } else {
                              provider.addTab(
                                  initialUrl: targetUrl,
                                  initialTitle: bookmark.title,
                                  switchToNewTab: true);
                            }
                            Navigator.of(context).pop();
                          },
                        ),
                        const Divider(color: Colors.white12, height: 1),
                        ListTile(
                          leading: const Icon(Icons.tab, color: Colors.blueAccent),
                          title: const Text('在新标签页中打开', style: TextStyle(color: Colors.white)),
                          onTap: () {
                            Navigator.pop(ctx);
                            provider.addTab(
                              initialUrl: targetUrl,
                              initialTitle: bookmark.title,
                              switchToNewTab: true,
                            );
                            Navigator.of(context).pop();
                          },
                        ),
                        const Divider(color: Colors.white12, height: 1),
                        ListTile(
                          leading: const Icon(Icons.edit, color: Colors.amberAccent),
                          title: const Text('编辑', style: TextStyle(color: Colors.white)),
                          onTap: () {
                            Navigator.pop(ctx);
                            _showEditBookmarkDialog(context, provider, bookmark);
                          },
                        ),
                        const Divider(color: Colors.white12, height: 1),
                        ListTile(
                          leading: const Icon(Icons.copy, color: Colors.greenAccent),
                          title: const Text('复制链接地址', style: TextStyle(color: Colors.white)),
                          onTap: () {
                            Navigator.pop(ctx);
                            Clipboard.setData(ClipboardData(text: bookmark.url));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('已复制链接地址'),
                                duration: Duration(seconds: 1),
                              ),
                            );
                          },
                        ),
                        const Divider(color: Colors.white12, height: 1),
                        ListTile(
                          leading: const Icon(Icons.delete, color: Colors.redAccent),
                          title: const Text('删除书签', style: TextStyle(color: Colors.redAccent)),
                          onTap: () {
                            Navigator.pop(ctx);
                            provider.removeBookmark(bookmark);
                          },
                        ),
                      ],
                    ),
                  ),
                );
              },
              trailing: IconButton(
                icon: const Icon(Icons.close, size: 16),
                onPressed: () {
                  showDialog(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('确认删除'),
                      content: Text('确定要删除书签 "${bookmark.title}" 吗？'),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('取消'),
                        ),
                        TextButton(
                          onPressed: () {
                            provider.removeBookmark(bookmark);
                            Navigator.pop(ctx);
                          },
                          child: const Text('删除',
                              style: TextStyle(color: Colors.red)),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
                            );
                          },
                        ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildHistoryList() {
    return Consumer<BrowserProvider>(
      builder: (context, provider, child) {
        final filteredHistory = _filterByQuery<HistoryItem>(
          provider.history,
          _historyQuery,
          (h) => h.title,
          (h) => h.url,
        );
        final textColor =
            provider.isDarkMode ? Colors.white : Colors.black87;
        final subtitleColor =
            provider.isDarkMode ? Colors.white70 : Colors.black54;

        return Column(
          children: [
            _buildSearchBar(
              controller: _historySearchController,
              query: _historyQuery,
              hintText: '搜索历史记录标题或网址...',
              isDarkMode: provider.isDarkMode,
              onChanged: (val) => setState(() => _historyQuery = val),
            ),
            Expanded(
              child: provider.history.isEmpty
                  ? Center(
                      child: Text('暂无历史记录',
                          style: TextStyle(color: subtitleColor)),
                    )
                  : filteredHistory.isEmpty
                      ? Center(
                          child: Text('未找到匹配的历史记录',
                              style: TextStyle(color: subtitleColor)),
                        )
                      : ListView.separated(
                          itemCount: filteredHistory.length,
                          separatorBuilder: (context, index) =>
                              const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final item = filteredHistory[index];

                            return _buildSwipeToDeleteItem(
                              itemKey: ObjectKey(item),
                              onDismissed: () {
                                provider.removeHistory(item);
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('已删除历史记录'),
                                    duration: Duration(seconds: 1),
                                  ),
                                );
                              },
                              child: ListTile(
              title: Text(item.title,
                  style:
                      TextStyle(color: textColor, fontWeight: FontWeight.bold),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(item.url,
                      style: TextStyle(color: subtitleColor),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                  Text(
                    '${item.visitedAt.year}-${item.visitedAt.month.toString().padLeft(2, '0')}-${item.visitedAt.day.toString().padLeft(2, '0')} ${item.visitedAt.hour.toString().padLeft(2, '0')}:${item.visitedAt.minute.toString().padLeft(2, '0')}:${item.visitedAt.second.toString().padLeft(2, '0')}',
                    style: TextStyle(color: subtitleColor, fontSize: 12),
                    maxLines: 1,
                  ),
                ],
              ),
              isThreeLine: true,
              onTap: () {
                final targetUrl = BrowserProvider.normalizeUrl(item.url);
                final currentTab = provider.currentTab;
                if (currentTab != null && currentTab.controller != null) {
                  currentTab.url = targetUrl;
                  currentTab.title = item.title;
                  provider.updateTabInfo(
                      provider.currentIndex, targetUrl, item.title);
                  currentTab.controller?.loadUrl(
                      urlRequest: URLRequest(url: WebUri(targetUrl)));
                } else {
                  provider.addTab(
                      initialUrl: targetUrl,
                      initialTitle: item.title,
                      switchToNewTab: true);
                }
                Navigator.of(context).pop();
              },
              onLongPress: () {
                final targetUrl = BrowserProvider.normalizeUrl(item.url);
                showModalBottomSheet(
                  context: context,
                  backgroundColor: const Color(0xFF2C2C2C),
                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
                  ),
                  builder: (ctx) => SafeArea(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ListTile(
                          leading: const Icon(Icons.open_in_browser, color: Colors.white),
                          title: const Text('在当前窗口打开', style: TextStyle(color: Colors.white)),
                          onTap: () {
                            Navigator.pop(ctx);
                            final currentTab = provider.currentTab;
                            if (currentTab != null && currentTab.controller != null) {
                              currentTab.url = targetUrl;
                              currentTab.title = item.title;
                              provider.updateTabInfo(
                                  provider.currentIndex, targetUrl, item.title);
                              currentTab.controller?.loadUrl(
                                  urlRequest: URLRequest(url: WebUri(targetUrl)));
                            } else {
                              provider.addTab(
                                  initialUrl: targetUrl,
                                  initialTitle: item.title,
                                  switchToNewTab: true);
                            }
                            Navigator.of(context).pop();
                          },
                        ),
                        const Divider(color: Colors.white12, height: 1),
                        ListTile(
                          leading: const Icon(Icons.tab, color: Colors.blueAccent),
                          title: const Text('在新标签页中打开', style: TextStyle(color: Colors.white)),
                          onTap: () {
                            Navigator.pop(ctx);
                            provider.addTab(
                              initialUrl: targetUrl,
                              initialTitle: item.title,
                              switchToNewTab: true,
                            );
                            Navigator.of(context).pop();
                          },
                        ),
                        const Divider(color: Colors.white12, height: 1),
                        ListTile(
                          leading: const Icon(Icons.delete, color: Colors.redAccent),
                          title: const Text('删除此条记录', style: TextStyle(color: Colors.redAccent)),
                          onTap: () {
                            Navigator.pop(ctx);
                            provider.removeHistory(item);
                          },
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
                            );
                          },
                        ),
            ),
          ],
        );
      },
    );
  }

  void _showClearDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('确认清空'),
        content:
            Text(_tabController.index == 0 ? '确定要清空所有书签吗？' : '确定要清空所有历史记录吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              final provider = context.read<BrowserProvider>();
              if (_tabController.index == 0) {
                provider.clearBookmarks();
              } else {
                provider.clearHistory();
              }
              Navigator.pop(context);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }

  void _showActionsMenu(BuildContext parentContext) {
    final isBookmarks = _tabController.index == 0;
    showModalBottomSheet(
      context: parentContext,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => Container(
        margin: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFF333333),
          borderRadius: BorderRadius.circular(8),
        ),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isBookmarks) ...[
                _buildActionItem(Icons.add, '增加书签', () {
                  Navigator.pop(sheetContext);
                  _showAddBookmarkDialog(parentContext);
                }),
                const Divider(color: Colors.grey, height: 1),
                _buildActionItem(Icons.sort, '排序', () {
                  Navigator.pop(sheetContext);
                  showModalBottomSheet(
                    context: parentContext,
                    backgroundColor: Colors.transparent,
                    builder: (sortSheetContext) => Container(
                      margin: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: const Color(0xFF333333),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SafeArea(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildActionItem(null, '按地址排序', () {
                              parentContext
                                  .read<BrowserProvider>()
                                  .sortBookmarks('url');
                              Navigator.pop(sortSheetContext);
                            }),
                            const Divider(color: Colors.grey, height: 1),
                            _buildActionItem(null, '按名称排序', () {
                              parentContext
                                  .read<BrowserProvider>()
                                  .sortBookmarks('name');
                              Navigator.pop(sortSheetContext);
                            }),
                            const Divider(color: Colors.grey, height: 1),
                            _buildActionItem(null, '按时间排序', () {
                              parentContext
                                  .read<BrowserProvider>()
                                  .sortBookmarks('time');
                              Navigator.pop(sortSheetContext);
                            }),
                            const Divider(color: Colors.grey, height: 1),
                            _buildActionItem(null, '取消', () {
                              Navigator.pop(sortSheetContext);
                            }),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
                const Divider(color: Colors.grey, height: 1),
              ],
              _buildActionItem(Icons.delete_outline, '清空', () {
                Navigator.pop(sheetContext);
                _showClearDialog(parentContext);
              }),
            ],
          ),
        ),
      ),
    );
  }

  /// 弹出编辑书签对话框（支持修改书签名称和地址）
  void _showEditBookmarkDialog(
      BuildContext context, BrowserProvider provider, Bookmark bookmark) {
    final messenger = ScaffoldMessenger.of(context);
    showDialog(
      context: context,
      builder: (_) => _BookmarkFormDialog(
        isEdit: true,
        initialTitle: bookmark.title,
        initialUrl: bookmark.url,
        onConfirm: (newTitle, newUrl) {
          provider.updateBookmark(bookmark, newTitle, newUrl);
          messenger.showSnackBar(
            const SnackBar(
              content: Text('书签已更新'),
              duration: Duration(seconds: 1),
            ),
          );
        },
      ),
    );
  }

  void _showAddBookmarkDialog(BuildContext context) {
    final provider = context.read<BrowserProvider>();
    String initialTitle = provider.currentTab?.title ?? '';
    String initialUrl = provider.currentTab?.url ?? '';

    if (initialUrl == 'about:blank' || initialUrl.endsWith('welcome.html')) {
      initialTitle = 'Auok浏览器';
      initialUrl = 'about:blank';
    }

    showDialog(
      context: context,
      builder: (_) => _BookmarkFormDialog(
        isEdit: false,
        initialTitle: initialTitle,
        initialUrl: initialUrl,
        onConfirm: (title, url) {
          provider.addBookmark(url, title);
        },
      ),
    );
  }

  Widget _buildActionItem(IconData? icon, String label, VoidCallback onTap) {
    return ListTile(
      leading: icon != null ? Icon(icon, color: Colors.white) : null,
      title: Text(
        label,
        style: const TextStyle(color: Colors.white),
        textAlign: icon == null ? TextAlign.center : TextAlign.start,
      ),
      onTap: onTap,
      dense: true,
    );
  }
}

/// 书签新增/编辑表单弹窗（内部托管并安全释放 TextEditingController）
class _BookmarkFormDialog extends StatefulWidget {
  final bool isEdit;
  final String initialTitle;
  final String initialUrl;
  final void Function(String title, String url) onConfirm;

  const _BookmarkFormDialog({
    required this.isEdit,
    required this.initialTitle,
    required this.initialUrl,
    required this.onConfirm,
  });

  @override
  State<_BookmarkFormDialog> createState() => _BookmarkFormDialogState();
}

class _BookmarkFormDialogState extends State<_BookmarkFormDialog> {
  late final TextEditingController _titleController;
  late final TextEditingController _urlController;

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController(text: widget.initialTitle);
    _urlController = TextEditingController(text: widget.initialUrl);
  }

  @override
  void dispose() {
    _titleController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF333333),
      title: Row(
        children: [
          Icon(
            widget.isEdit ? Icons.edit : Icons.star,
            color: widget.isEdit ? Colors.amberAccent : Colors.white,
          ),
          const SizedBox(width: 8),
          Text(
            widget.isEdit ? '编辑书签' : '增加书签',
            style: const TextStyle(color: Colors.white),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _titleController,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              labelText: '名称:',
              labelStyle: TextStyle(color: Colors.grey),
              enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: Colors.grey)),
              focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: Colors.white)),
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _urlController,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              labelText: '地址:',
              labelStyle: TextStyle(color: Colors.grey),
              enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: Colors.grey)),
              focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: Colors.white)),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(
            '取消',
            style: TextStyle(
                color: widget.isEdit ? Colors.white70 : Colors.white),
          ),
        ),
        TextButton(
          onPressed: () {
            final newTitle = _titleController.text.trim();
            final newUrl = _urlController.text.trim();
            if (newTitle.isNotEmpty && newUrl.isNotEmpty) {
              widget.onConfirm(newTitle, newUrl);
              Navigator.pop(context);
            } else if (!widget.isEdit) {
              Navigator.pop(context);
            }
          },
          child: Text(
            widget.isEdit ? '保存' : '确定',
            style: TextStyle(
                color: widget.isEdit ? Colors.amberAccent : Colors.white),
          ),
        ),
      ],
    );
  }
}
