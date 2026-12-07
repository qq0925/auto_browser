import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/browser_provider.dart';
import '../services/background_keep_alive_service.dart';
import '../theme/app_dialog_theme.dart';
import 'privacy_policy_dialog.dart';

class BrowserSettingsDialog extends StatefulWidget {
  const BrowserSettingsDialog({super.key});

  @override
  State<BrowserSettingsDialog> createState() => _BrowserSettingsDialogState();
}

class _BrowserSettingsDialogState extends State<BrowserSettingsDialog>
    with WidgetsBindingObserver {
  String _cacheSizeText = '计算中...';
  bool _isClearingCache = false;
  bool? _isIgnoringBatteryOpt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadCacheSize();
    _loadBatteryOptStatus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadBatteryOptStatus();
    }
  }

  Future<void> _loadBatteryOptStatus() async {
    if (kIsWeb || !Platform.isAndroid) return;
    final ignoring =
        await BackgroundKeepAliveService.isIgnoringBatteryOptimizations();
    if (mounted) {
      setState(() {
        _isIgnoringBatteryOpt = ignoring;
      });
    }
  }

  Future<void> _loadCacheSize() async {
    final provider = context.read<BrowserProvider>();
    final size = await provider.getCacheSizeString();
    if (mounted) {
      setState(() {
        _cacheSizeText = size;
      });
    }
  }

  Future<void> _handleClearCache(BrowserProvider provider) async {
    final isDarkMode = provider.isDarkMode;
    final dialogBg = isDarkMode ? const Color(0xFF2C2C2C) : Colors.white;
    final titleColor = isDarkMode ? Colors.white : Colors.black87;
    final contentColor = isDarkMode ? Colors.white70 : Colors.black54;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: dialogBg,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            const Icon(Icons.cleaning_services_rounded,
                color: Colors.blue, size: 24),
            const SizedBox(width: 8),
            Text('清空缓存',
                style: TextStyle(
                    color: titleColor,
                    fontSize: 18,
                    fontWeight: FontWeight.bold)),
          ],
        ),
        content: Text(
          '确定要清空浏览器缓存吗？\n\n此操作将清理网页临时数据、离线脚本与图片缓存，释放本地存储空间。您的书签、保存的账号和浏览历史记录不会受到影响。',
          style: TextStyle(color: contentColor, fontSize: 14, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: Text('取消',
                style: TextStyle(
                    color: isDarkMode ? Colors.white60 : Colors.grey.shade700)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.blue,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
            ),
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: const Text('确定清空'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      setState(() {
        _isClearingCache = true;
      });
      await provider.clearCache();
      if (mounted) {
        setState(() {
          _isClearingCache = false;
          _cacheSizeText = '0.0 MB';
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('浏览器缓存已清空'),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDarkMode =
        context.select<BrowserProvider, bool>((p) => p.isDarkMode);
    final theme = AppDialogTheme.of(context, isDarkOverride: isDarkMode);
    final backgroundColor = theme.surfaceBg;
    final textColor = theme.textPrimary;
    final dividerColor = theme.borderColor;

    return Dialog(
      backgroundColor: backgroundColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppDialogTheme.dialogRadius),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.8, // 最大高度为屏幕的 80%
        ),
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '浏览器设置',
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: textColor,
                  ),
                ),
                const SizedBox(height: 24),
                _buildSectionTitle('浏览器标识 (UA)', textColor),
                const SizedBox(height: 12),
                Consumer<BrowserProvider>(
                  builder: (context, provider, child) {
                    return Column(
                      children: [
                        _buildRadioItem(
                          context,
                          '手机 (Mobile)',
                          'Mobile',
                          provider.userAgent,
                          textColor,
                          (val) => provider.setUserAgent(val!),
                        ),
                        _buildRadioItem(
                          context,
                          '平板 (Tablet)',
                          'Tablet',
                          provider.userAgent,
                          textColor,
                          (val) => provider.setUserAgent(val!),
                        ),
                        _buildRadioItem(
                          context,
                          '电脑 (Desktop)',
                          'Desktop',
                          provider.userAgent,
                          textColor,
                          (val) => provider.setUserAgent(val!),
                        ),
                      ],
                    );
                  },
                ),
                Divider(height: 32, color: dividerColor),
                _buildSectionTitle('显示设置', textColor),
                const SizedBox(height: 12),
                Consumer<BrowserProvider>(
                  builder: (context, provider, child) {
                    return Column(
                      children: [
                        SwitchListTile(
                          title: Text('夜间模式',
                              style: TextStyle(color: textColor)),
                          value: provider.isDarkMode,
                          onChanged: (value) => provider.toggleDarkMode(value),
                          activeColor: Colors.blue,
                          contentPadding: EdgeInsets.zero,
                        ),
                        SwitchListTile(
                          title: Text('屏幕常亮',
                              style: TextStyle(color: textColor)),
                          value: provider.keepScreenOn,
                          onChanged: (value) =>
                              provider.toggleKeepScreenOn(value),
                          activeColor: Colors.blue,
                          contentPadding: EdgeInsets.zero,
                        ),
                        SwitchListTile(
                          title: Text('后台运行保活',
                              style: TextStyle(color: textColor)),
                          subtitle: Text(
                            !kIsWeb && Platform.isAndroid
                                ? '运行脚本时开启前台常驻通知与 CPU 保活，降低切后台被杀概率'
                                : (!kIsWeb && Platform.isIOS
                                    ? '运行脚本时开启混音静音后台保活，切后台或锁屏继续执行（建议配无图模式）'
                                    : '桌面端最小化窗口即可保持脚本持续执行（请关闭系统睡眠）'),
                            style: const TextStyle(
                                color: Colors.grey, fontSize: 12),
                          ),
                          value: provider.backgroundKeepAlive,
                          onChanged: (value) =>
                              provider.toggleBackgroundKeepAlive(value),
                          activeColor: Colors.blue,
                          contentPadding: EdgeInsets.zero,
                        ),
                        if (!kIsWeb &&
                            Platform.isAndroid &&
                            provider.backgroundKeepAlive)
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: isDarkMode
                                  ? Colors.white.withValues(alpha: 0.05)
                                  : Colors.blue.withValues(alpha: 0.06),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  _isIgnoringBatteryOpt == true
                                      ? Icons.verified_user_outlined
                                      : Icons.battery_saver_outlined,
                                  size: 16,
                                  color: _isIgnoringBatteryOpt == true
                                      ? Colors.green
                                      : Colors.orange,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    _isIgnoringBatteryOpt == true
                                        ? '电池优化白名单：已放行'
                                        : '建议关闭系统电池优化（允许后台高耗电）',
                                    style: TextStyle(
                                      color: isDarkMode
                                          ? Colors.white70
                                          : Colors.black87,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                                if (_isIgnoringBatteryOpt != true)
                                  TextButton(
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 8, vertical: 4),
                                      minimumSize: Size.zero,
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    onPressed: () async {
                                      await BackgroundKeepAliveService
                                          .requestIgnoreBatteryOptimizations();
                                      await _loadBatteryOptStatus();
                                    },
                                    child: const Text('去设置',
                                        style: TextStyle(fontSize: 12)),
                                  ),
                              ],
                            ),
                          ),
                        SwitchListTile(
                          title: Text('广告与浮窗拦截',
                              style: TextStyle(color: textColor)),
                          subtitle: Text('屏蔽常见广告弹窗与全屏遮罩',
                              style: TextStyle(color: Colors.grey, fontSize: 12)),
                          value: provider.isAdBlockEnabled,
                          onChanged: (value) => provider.toggleAdBlock(value),
                          activeColor: Colors.blue,
                          contentPadding: EdgeInsets.zero,
                        ),
                        SwitchListTile(
                          title: Text('无图模式（全局）',
                              style: TextStyle(color: textColor)),
                          subtitle: Text('屏蔽网页图片与背景图，降低内存并提升挂机速度',
                              style: TextStyle(color: Colors.grey, fontSize: 12)),
                          value: provider.isNoImageMode,
                          onChanged: (value) => provider.toggleNoImageMode(value),
                          activeColor: Colors.blue,
                          contentPadding: EdgeInsets.zero,
                        ),
                        SwitchListTile(
                          title:
                              Text('全局静音', style: TextStyle(color: textColor)),
                          subtitle: const Text(
                            '一键静音所有标签页网页音视频（未单独覆盖的窗口均继承）',
                            style: TextStyle(color: Colors.grey, fontSize: 12),
                          ),
                          value: provider.isGlobalMuted,
                          onChanged: (value) =>
                              provider.toggleGlobalMute(value),
                          activeColor: Colors.blue,
                          contentPadding: EdgeInsets.zero,
                        ),
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('网页字体大小',
                              style: TextStyle(color: textColor)),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                provider.fontSize,
                                style: TextStyle(
                                  color: isDarkMode
                                      ? Colors.white70
                                      : Colors.black54,
                                  fontSize: 14,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(Icons.chevron_right,
                                  size: 18,
                                  color: isDarkMode
                                      ? Colors.white54
                                      : Colors.grey),
                            ],
                          ),
                          onTap: () => _showFontSizeDialog(
                            context,
                            provider,
                            isDarkMode,
                            textColor,
                            backgroundColor,
                            dividerColor,
                          ),
                        ),
                      ],
                    );
                  },
                ),
                Divider(height: 32, color: dividerColor),
                _buildSectionTitle('搜索引擎', textColor),
                const SizedBox(height: 12),
                Consumer<BrowserProvider>(
                  builder: (context, provider, child) {
                    return Column(
                      children: [
                        _buildRadioItem(
                          context,
                          '百度 (Baidu)',
                          'Baidu',
                          provider.searchEngine,
                          textColor,
                          (val) => provider.setSearchEngine(val!),
                        ),
                        _buildRadioItem(
                          context,
                          '必应 (Bing)',
                          'Bing',
                          provider.searchEngine,
                          textColor,
                          (val) => provider.setSearchEngine(val!),
                        ),
                        _buildRadioItem(
                          context,
                          '谷歌 (Google)',
                          'Google',
                          provider.searchEngine,
                          textColor,
                          (val) => provider.setSearchEngine(val!),
                        ),
                      ],
                    );
                  },
                ),
                Divider(height: 32, color: dividerColor),
                _buildSectionTitle('数据与历史', textColor),
                const SizedBox(height: 8),
                Consumer<BrowserProvider>(
                  builder: (context, provider, child) {
                    final days = provider.maxHistoryDays;
                    final currentText = days == 0 ? '永久' : '$days天';
                    return Column(
                      children: [
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            '最大历史记录保存天数',
                            style: TextStyle(color: textColor, fontSize: 15),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '当前:$currentText',
                                style: TextStyle(
                                  color: isDarkMode
                                      ? Colors.white60
                                      : Colors.black54,
                                  fontSize: 14,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(
                                Icons.chevron_right,
                                size: 18,
                                color: isDarkMode ? Colors.white54 : Colors.grey,
                              ),
                            ],
                          ),
                          onTap: () => _showHistoryDaysDialog(
                            context,
                            provider,
                            isDarkMode,
                            textColor,
                            backgroundColor,
                            dividerColor,
                          ),
                        ),
                        Divider(height: 16, color: dividerColor),
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            '清空浏览器缓存',
                            style: TextStyle(color: textColor, fontSize: 15),
                          ),
                          subtitle: Text(
                            '清除网页临时文件与图片缓存',
                            style: TextStyle(
                              color: isDarkMode
                                  ? Colors.white54
                                  : Colors.black45,
                              fontSize: 12,
                            ),
                          ),
                          trailing: _isClearingCache
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2),
                                )
                              : Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      _cacheSizeText,
                                      style: TextStyle(
                                        color: isDarkMode
                                          ? Colors.white60
                                          : Colors.black54,
                                        fontSize: 14,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    Icon(
                                      Icons.chevron_right,
                                      size: 18,
                                      color: isDarkMode
                                          ? Colors.white54
                                          : Colors.grey,
                                    ),
                                  ],
                                ),
                          onTap: _isClearingCache
                              ? null
                              : () => _handleClearCache(provider),
                        ),
                      ],
                    );
                  },
                ),
                Divider(height: 32, color: dividerColor),
                _buildSectionTitle('合规与法律条款', textColor),
                const SizedBox(height: 8),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.privacy_tip_outlined, color: Colors.blue, size: 20),
                  title: Text('隐私政策 (Privacy Policy)',
                      style: TextStyle(color: textColor, fontSize: 15)),
                  trailing: Icon(Icons.chevron_right, size: 18, color: isDarkMode ? Colors.white54 : Colors.grey),
                  onTap: () => PrivacyPolicyDialog.show(context, initialTabIndex: 0),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.description_outlined, color: Colors.blue, size: 20),
                  title: Text('用户服务协议 (Terms of Service)',
                      style: TextStyle(color: textColor, fontSize: 15)),
                  trailing: Icon(Icons.chevron_right, size: 18, color: isDarkMode ? Colors.white54 : Colors.grey),
                  onTap: () => PrivacyPolicyDialog.show(context, initialTabIndex: 1),
                ),
                const SizedBox(height: 24),
                SizedBox(
                  width: double.infinity,
                  child: TextButton(
                    onPressed: () => Navigator.pop(context),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      backgroundColor: Colors.blue,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    child: const Text(
                      '完成',
                      style: TextStyle(color: Colors.white, fontSize: 16),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 弹出最大历史记录保存天数选择框
  void _showHistoryDaysDialog(
    BuildContext context,
    BrowserProvider provider,
    bool isDarkMode,
    Color textColor,
    Color backgroundColor,
    Color dividerColor,
  ) {
    final options = [
      {'label': '1天', 'value': 1},
      {'label': '4天', 'value': 4},
      {'label': '7天', 'value': 7},
      {'label': '15天', 'value': 15},
      {'label': '30天', 'value': 30},
      {'label': '永久保存', 'value': 0},
    ];

    showDialog(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: backgroundColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20.0, vertical: 4.0),
                child: Text(
                  '最大历史记录保存天数',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                    color: textColor,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Divider(height: 1, color: dividerColor),
              ...options.map((option) {
                final isSelected = provider.maxHistoryDays == option['value'];
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      onTap: () {
                        provider.setMaxHistoryDays(option['value'] as int);
                        Navigator.pop(dialogContext);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20.0,
                          vertical: 14.0,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              option['label'] as String,
                              style: TextStyle(
                                fontSize: 16,
                                color: isSelected
                                    ? textColor
                                    : (isDarkMode
                                        ? Colors.white60
                                        : Colors.black54),
                                fontWeight: isSelected
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                            if (isSelected)
                              const Icon(
                                Icons.check,
                                color: Colors.blue,
                                size: 20,
                              ),
                          ],
                        ),
                      ),
                    ),
                    Divider(height: 1, color: dividerColor),
                  ],
                );
              }),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSectionTitle(String title, Color textColor) {
    return Text(
      title,
      style: TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.bold,
        color: textColor,
      ),
    );
  }

  Widget _buildRadioItem(BuildContext context, String label, String value,
      String groupValue, Color textColor, ValueChanged<String?> onChanged) {
    return RadioListTile<String>(
      title: Text(label, style: TextStyle(color: textColor)),
      value: value,
      groupValue: groupValue,
      onChanged: onChanged,
      contentPadding: EdgeInsets.zero,
      activeColor: Colors.blue,
      dense: true,
    );
  }

  /// 弹出网页字体大小选择框
  void _showFontSizeDialog(
    BuildContext context,
    BrowserProvider provider,
    bool isDarkMode,
    Color textColor,
    Color backgroundColor,
    Color dividerColor,
  ) {
    final options = [
      {'label': '最大 (130%)', 'value': '最大'},
      {'label': '较大 (115%)', 'value': '较大'},
      {'label': '普通 (100%)', 'value': '普通'},
      {'label': '较小 (85%)', 'value': '较小'},
      {'label': '最小 (75%)', 'value': '最小'},
    ];

    showDialog(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: backgroundColor,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20.0, vertical: 4.0),
                child: Text(
                  '网页字体大小',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                    color: textColor,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Divider(height: 1, color: dividerColor),
              ...options.map((option) {
                final isSelected = provider.fontSize == option['value'];
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      onTap: () {
                        provider.setFontSize(option['value']!);
                        Navigator.pop(dialogContext);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 20.0, vertical: 12.0),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              option['label']!,
                              style: TextStyle(
                                color: isSelected ? Colors.blue : textColor,
                                fontSize: 15,
                                fontWeight: isSelected
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                            if (isSelected)
                              const Icon(Icons.check,
                                  color: Colors.blue, size: 20),
                          ],
                        ),
                      ),
                    ),
                    Divider(height: 1, color: dividerColor.withValues(alpha: 0.5)),
                  ],
                );
              }),
            ],
          ),
        ),
      ),
    );
  }
}
