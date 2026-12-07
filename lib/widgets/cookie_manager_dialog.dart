import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as path;
import '../services/cookie_service.dart';
import '../services/download_service.dart';
import '../theme/app_dialog_theme.dart';

/// 现代化 Cookie 与多账号会话管理对话框
class CookieManagerDialog extends StatefulWidget {
  final String currentUrl;
  final VoidCallback? onReloadRequired;

  const CookieManagerDialog({
    super.key,
    required this.currentUrl,
    this.onReloadRequired,
  });

  @override
  State<CookieManagerDialog> createState() => _CookieManagerDialogState();
}

class _CookieManagerDialogState extends State<CookieManagerDialog>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  List<Cookie> _currentCookies = [];
  List<Map<String, dynamic>> _savedProfiles = [];
  bool _isLoading = true;
  String _domain = '';

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _extractDomain();
    _loadData();
  }

  void _extractDomain() {
    try {
      final uri = Uri.parse(widget.currentUrl);
      _domain = uri.host;
    } catch (_) {
      _domain = '';
    }
  }

  Future<void> _loadData() async {
    if (!mounted) return;
    setState(() => _isLoading = true);
    final cookies = await CookieService.getCookies(widget.currentUrl);
    final profiles = await CookieService.getSavedProfiles(domain: _domain);
    if (mounted) {
      setState(() {
        _currentCookies = cookies;
        _savedProfiles = profiles;
        _isLoading = false;
      });
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  void _showSaveProfileDialog() {
    showDialog(
      context: context,
      builder: (_) => _SaveCookieProfileDialog(
        domain: _domain,
        cookies: _currentCookies,
        onSaved: (name) {
          if (mounted) {
            _loadData();
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('已成功保存账号存档: $name')),
            );
          }
        },
      ),
    );
  }

  void _exportCookies() {
    if (_currentCookies.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前站点暂无 Cookie 可导出')),
      );
      return;
    }
    final list = _currentCookies
        .map((c) => {
              'name': c.name,
              'value': c.value,
              'domain': c.domain,
              'path': c.path,
            })
        .toList();
    final jsonStr = jsonEncode(list);
    Clipboard.setData(ClipboardData(text: jsonStr));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('当前站点 Cookie JSON 已复制到剪贴板')),
    );
  }

  Future<void> _exportAllProfilesBackup() async {
    final backupJson = await CookieService.exportAllProfilesBackupJson();
    await Clipboard.setData(ClipboardData(text: backupJson));
    String extraInfo = '（已复制到剪贴板）';
    try {
      final dir = await DownloadService.getDownloadDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final file = File(path.join(dir, 'auok_cookie_backup_$ts.json'));
      await file.writeAsString(backupJson);
      extraInfo = '（已复制并保存至 ${file.path}）';
    } catch (_) {}
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('全部账号存档备份导出成功 $extraInfo')),
      );
    }
  }

  void _showImportJsonDialog({required bool isProfilesBackup}) {
    showDialog(
      context: context,
      builder: (_) => _ImportCookieJsonDialog(
        isProfilesBackup: isProfilesBackup,
        currentUrl: widget.currentUrl,
        onImported: (count) async {
          if (!mounted) return;
          await _loadData();
          if (!isProfilesBackup && count > 0) {
            widget.onReloadRequired?.call();
          }
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  count > 0
                      ? (isProfilesBackup
                          ? '成功导入 $count 个账号 Cookie 存档'
                          : '成功导入 $count 条 Cookie 到当前站点')
                      : '未识别到有效的 Cookie 数据',
                ),
              ),
            );
          }
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = AppDialogTheme.of(context);

    return Dialog(
      backgroundColor: theme.surfaceBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppDialogTheme.dialogRadius),
      ),
      child: SizedBox(
        width: MediaQuery.of(context).size.width * 0.92,
        height: 540,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Column(
            children: [
              theme.buildHeader(
                context,
                title: '会话与 Cookie 管理',
                subtitle: _domain.isNotEmpty
                    ? '当前站点: $_domain'
                    : widget.currentUrl,
                icon: Icons.cookie_outlined,
                iconColor: theme.accent,
              ),
              TabBar(
                controller: _tabController,
                labelColor: theme.accent,
                unselectedLabelColor: theme.textSecondary,
                indicatorColor: theme.accent,
                tabs: [
                  Tab(text: '当前 Cookie (${_currentCookies.length})'),
                  Tab(text: '多账号存档 (${_savedProfiles.length})'),
                ],
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: _isLoading
                      ? const Center(child: CircularProgressIndicator())
                      : TabBarView(
                          controller: _tabController,
                          children: [
                            _buildCurrentCookiesTab(theme),
                            _buildProfilesTab(theme),
                          ],
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCurrentCookiesTab(AppDialogTheme theme) {
    return Column(
      children: [
        Expanded(
          child: _currentCookies.isEmpty
              ? Center(
                  child: Text(
                    '当前站点暂无 Cookie 数据\n可点击下方“导入 JSON”恢复会话',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: theme.textSecondary, fontSize: 13),
                  ),
                )
              : ListView.separated(
                  itemCount: _currentCookies.length,
                  separatorBuilder: (_, __) =>
                      Divider(height: 1, color: theme.borderColor),
                  itemBuilder: (context, index) {
                    final cookie = _currentCookies[index];
                    return ListTile(
                      dense: true,
                      title: Text(
                        cookie.name,
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: theme.textPrimary,
                        ),
                      ),
                      subtitle: Text(
                        cookie.value.toString(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: theme.textSecondary),
                      ),
                      trailing: IconButton(
                        icon: Icon(Icons.copy,
                            size: 16, color: theme.textSecondary),
                        onPressed: () {
                          Clipboard.setData(
                            ClipboardData(
                                text: '${cookie.name}=${cookie.value}'),
                          );
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('已复制: ${cookie.name}')),
                          );
                        },
                      ),
                    );
                  },
                ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.save, size: 15),
              label: const Text('存为新账号', style: TextStyle(fontSize: 12)),
              onPressed: _showSaveProfileDialog,
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.file_upload_outlined, size: 15),
              label: const Text('导出 JSON', style: TextStyle(fontSize: 12)),
              onPressed: _exportCookies,
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.file_download_outlined, size: 15),
              label: const Text('导入 JSON', style: TextStyle(fontSize: 12)),
              onPressed: () => _showImportJsonDialog(isProfilesBackup: false),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red.shade700,
                foregroundColor: Colors.white,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.delete_outline, size: 15),
              label: const Text('清理站点', style: TextStyle(fontSize: 12)),
              onPressed: () async {
                await CookieService.clearCookiesForUrl(widget.currentUrl);
                await _loadData();
                widget.onReloadRequired?.call();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已清除当前站点 Cookie 并刷新')),
                  );
                }
              },
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildProfilesTab(AppDialogTheme theme) {
    return Column(
      children: [
        Expanded(
          child: _savedProfiles.isEmpty
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.folder_open,
                          size: 48, color: theme.textSecondary),
                      const SizedBox(height: 12),
                      Text('暂无已保存的账号存档',
                          style: TextStyle(color: theme.textSecondary)),
                      const SizedBox(height: 10),
                      ElevatedButton(
                        onPressed: _showSaveProfileDialog,
                        child: const Text('保存当前 Cookie 为账号'),
                      ),
                    ],
                  ),
                )
              : ListView.builder(
                  itemCount: _savedProfiles.length,
                  itemBuilder: (context, index) {
                    final profile = _savedProfiles[index];
                    final name = profile['profileName'] as String;
                    final createdAt = profile['createdAt'] as String? ?? '';
                    final cookies = profile['cookies'] as List? ?? [];

                    return Container(
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      decoration: BoxDecoration(
                        color: theme.cardBg,
                        borderRadius:
                            BorderRadius.circular(AppDialogTheme.cardRadius),
                        border: Border.all(color: theme.borderColor),
                      ),
                      child: ListTile(
                        leading: CircleAvatar(
                          backgroundColor: theme.accentSoft,
                          child: Text(
                            name.isNotEmpty ? name.substring(0, 1) : 'U',
                            style: TextStyle(
                                color: theme.accent,
                                fontWeight: FontWeight.bold),
                          ),
                        ),
                        title: Text(
                          name,
                          style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: theme.textPrimary),
                        ),
                        subtitle: Text(
                          'Cookie: ${cookies.length} 项 | $createdAt',
                          style: TextStyle(
                              fontSize: 11, color: theme.textSecondary),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '切换到此账号',
                              icon: const Icon(Icons.login, color: Colors.green),
                              onPressed: () async {
                                final navigator = Navigator.of(context);
                                final messenger = ScaffoldMessenger.of(context);
                                await CookieService.applyProfile(
                                  profileName: name,
                                  urlString: widget.currentUrl,
                                );
                                widget.onReloadRequired?.call();
                                if (mounted) {
                                  navigator.pop();
                                  messenger.showSnackBar(
                                    SnackBar(
                                        content:
                                            Text('已成功切换到账号: $name 并重新加载')),
                                  );
                                }
                              },
                            ),
                            IconButton(
                              tooltip: '删除此存档',
                              icon: const Icon(Icons.delete,
                                  color: Colors.redAccent, size: 20),
                              onPressed: () async {
                                await CookieService.deleteProfile(name);
                                if (mounted) {
                                  _loadData();
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                icon: const Icon(Icons.backup_outlined, size: 15),
                label: const Text('导出全部备份', style: TextStyle(fontSize: 12)),
                onPressed: _exportAllProfilesBackup,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: theme.accent,
                  foregroundColor: Colors.white,
                ),
                icon: const Icon(Icons.restore_outlined, size: 15),
                label: const Text('导入备份合并', style: TextStyle(fontSize: 12)),
                onPressed: () =>
                    _showImportJsonDialog(isProfilesBackup: true),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// 账号存档命名输入框弹窗（内部托管并安全释放 TextEditingController）
class _SaveCookieProfileDialog extends StatefulWidget {
  final String domain;
  final List<dynamic> cookies;
  final void Function(String name) onSaved;

  const _SaveCookieProfileDialog({
    required this.domain,
    required this.cookies,
    required this.onSaved,
  });

  @override
  State<_SaveCookieProfileDialog> createState() =>
      _SaveCookieProfileDialogState();
}

class _SaveCookieProfileDialogState extends State<_SaveCookieProfileDialog> {
  final TextEditingController _nameController = TextEditingController();

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = AppDialogTheme.of(context);
    return AlertDialog(
      backgroundColor: theme.surfaceBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppDialogTheme.dialogRadius),
      ),
      title: Text('保存为账号存档', style: TextStyle(color: theme.textPrimary)),
      content: TextField(
        controller: _nameController,
        autofocus: true,
        style: TextStyle(color: theme.textPrimary),
        decoration: const InputDecoration(
          hintText: '输入账号别名 (如：主账号 / 测试小号)',
          border: OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: theme.accent,
            foregroundColor: Colors.white,
          ),
          onPressed: () async {
            final name = _nameController.text.trim();
            if (name.isEmpty) return;
            await CookieService.saveProfile(
              profileName: name,
              domain: widget.domain,
              cookies: widget.cookies.cast(),
            );
            if (context.mounted) {
              Navigator.pop(context);
              widget.onSaved(name);
            }
          },
          child: const Text('保存'),
        ),
      ],
    );
  }
}

/// 导入 Cookie JSON 或多账号存档备份的弹窗
class _ImportCookieJsonDialog extends StatefulWidget {
  final bool isProfilesBackup;
  final String currentUrl;
  final Future<void> Function(int count) onImported;

  const _ImportCookieJsonDialog({
    required this.isProfilesBackup,
    required this.currentUrl,
    required this.onImported,
  });

  @override
  State<_ImportCookieJsonDialog> createState() =>
      _ImportCookieJsonDialogState();
}

class _ImportCookieJsonDialogState extends State<_ImportCookieJsonDialog> {
  final TextEditingController _jsonController = TextEditingController();
  bool _isSubmitting = false;

  @override
  void dispose() {
    _jsonController.dispose();
    super.dispose();
  }

  Future<void> _pickFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['json', 'txt'],
      );
      if (result == null || result.files.isEmpty) return;
      final filePath = result.files.first.path;
      if (filePath != null) {
        final content = await File(filePath).readAsString();
        if (mounted) {
          setState(() => _jsonController.text = content);
        }
      }
    } catch (_) {}
  }

  Future<void> _submit() async {
    final raw = _jsonController.text.trim();
    if (raw.isEmpty) return;
    setState(() => _isSubmitting = true);
    int count = 0;
    if (widget.isProfilesBackup) {
      count = await CookieService.importProfilesBackupJson(raw);
    } else {
      count = await CookieService.importCookiesJson(
        urlString: widget.currentUrl,
        jsonContent: raw,
      );
    }
    if (mounted) {
      Navigator.pop(context);
      await widget.onImported(count);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = AppDialogTheme.of(context);
    return AlertDialog(
      backgroundColor: theme.surfaceBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppDialogTheme.dialogRadius),
      ),
      title: Text(
        widget.isProfilesBackup ? '导入多账号存档备份' : '导入当前站点 Cookie JSON',
        style: TextStyle(color: theme.textPrimary, fontSize: 16),
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  widget.isProfilesBackup
                      ? '粘贴导出的备份 JSON 或选择文件：'
                      : '粘贴 [{"name":...,"value":...}] 格式：',
                  style: TextStyle(color: theme.textSecondary, fontSize: 12),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: _pickFile,
                  icon: const Icon(Icons.folder_open, size: 15),
                  label: const Text('选文件', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _jsonController,
              maxLines: 6,
              style: TextStyle(
                color: theme.textPrimary,
                fontFamily: 'monospace',
                fontSize: 12,
              ),
              decoration: InputDecoration(
                filled: true,
                fillColor: theme.inputBg,
                hintText: '在此粘贴 JSON 内容...',
                border: OutlineInputBorder(
                  borderRadius:
                      BorderRadius.circular(AppDialogTheme.inputRadius),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSubmitting ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: theme.accent,
            foregroundColor: Colors.white,
          ),
          onPressed: _isSubmitting ? null : _submit,
          child: const Text('确认导入'),
        ),
      ],
    );
  }
}
