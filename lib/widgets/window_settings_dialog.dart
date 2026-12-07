import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/browser_tab.dart';
import '../providers/browser_provider.dart';
import '../providers/script_provider.dart';
import '../theme/app_dialog_theme.dart';

/// 单个标签窗口设置弹窗（长按标签页触发）
/// 支持配置窗口名称、独立代理服务器（关闭/wap代理/自定义+账密校验）与浏览器标识 UA（默认继承总设置）
class WindowSettingsDialog extends StatefulWidget {
  final int tabIndex;

  const WindowSettingsDialog({
    super.key,
    required this.tabIndex,
  });

  @override
  State<WindowSettingsDialog> createState() => _WindowSettingsDialogState();
}

class _WindowSettingsDialogState extends State<WindowSettingsDialog> {
  static const String _inheritUaKey = '跟随总设置';
  static const String _customUaKey = '自定义';
  static const String _inheritNoImageKey = '跟随总设置';

  late final TextEditingController _nameController;
  late final TextEditingController _proxyHostController;
  late final TextEditingController _proxyPortController;
  late final TextEditingController _proxyUserController;
  late final TextEditingController _proxyPassController;
  late final TextEditingController _uaTextController;
  late final TextEditingController _scheduleTimeController;
  late final TextEditingController _scheduleMinutesController;

  late String _proxyMode;
  late String _selectedUaMode;
  late String _noImageSetting;
  late String _muteSetting;
  late String _scheduleMode;
  late bool _scheduleRefreshBeforeRun;
  bool _isUpdatingUaProgrammatically = false;
  String? _errorText;
  late final dynamic _targetTab;
  bool _hasValidTab = false;

  @override
  void initState() {
    super.initState();
    final browser = context.read<BrowserProvider>();
    if (widget.tabIndex < 0 || widget.tabIndex >= browser.tabs.length) {
      _targetTab = null;
      _hasValidTab = false;
      _nameController = TextEditingController();
      _proxyMode = '关闭';
      _proxyHostController = TextEditingController();
      _proxyPortController = TextEditingController();
      _proxyUserController = TextEditingController();
      _proxyPassController = TextEditingController();
      _noImageSetting = _inheritNoImageKey;
      _muteSetting = _inheritNoImageKey;
      _scheduleMode = '关闭';
      _scheduleTimeController = TextEditingController(text: '00:00:00');
      _scheduleMinutesController = TextEditingController(text: '30');
      _scheduleRefreshBeforeRun = true;
      _selectedUaMode = _inheritUaKey;
      _uaTextController =
          TextEditingController(text: browser.currentUserAgentString);
      return;
    }
    final tab = browser.tabs[widget.tabIndex];
    _targetTab = tab;
    _hasValidTab = true;

    _nameController = TextEditingController(text: tab.customName ?? '');
    _proxyMode = (tab.proxyMode == 'wap代理' || tab.proxyMode == '自定义')
        ? tab.proxyMode
        : '关闭';
    _proxyHostController = TextEditingController(text: tab.proxyHost);
    _proxyPortController = TextEditingController(text: tab.proxyPort);
    _proxyUserController = TextEditingController(text: tab.proxyUsername);
    _proxyPassController = TextEditingController(text: tab.proxyPassword);

    _noImageSetting = tab.noImageMode == null
        ? _inheritNoImageKey
        : (tab.noImageMode! ? '开启' : '关闭');
    _muteSetting = tab.isMuted == null
        ? _inheritNoImageKey
        : (tab.isMuted! ? '开启' : '关闭');
    _scheduleMode = tab.scheduleMode;
    _scheduleTimeController = TextEditingController(text: tab.scheduleTimeText);
    _scheduleMinutesController =
        TextEditingController(text: tab.scheduleDelayMinutes.toString());
    _scheduleRefreshBeforeRun = tab.scheduleRefreshBeforeRun;

    final rawUa = tab.customUserAgent?.trim();
    String initialUaText;
    if (rawUa == null || rawUa.isEmpty || rawUa == _inheritUaKey || rawUa == '默认') {
      _selectedUaMode = _inheritUaKey;
      initialUaText = browser.currentUserAgentString;
    } else if (rawUa == 'Mobile' || rawUa == 'Tablet' || rawUa == 'Desktop') {
      _selectedUaMode = rawUa;
      initialUaText = browser.getUserAgentString(rawUa);
    } else {
      _selectedUaMode = _customUaKey;
      initialUaText = rawUa;
    }
    _uaTextController = TextEditingController(text: initialUaText);
  }

  @override
  void dispose() {
    _nameController.dispose();
    _proxyHostController.dispose();
    _proxyPortController.dispose();
    _proxyUserController.dispose();
    _proxyPassController.dispose();
    _uaTextController.dispose();
    _scheduleTimeController.dispose();
    _scheduleMinutesController.dispose();
    super.dispose();
  }

  void _setUaTextProgrammatically(String text) {
    _isUpdatingUaProgrammatically = true;
    _uaTextController.text = text;
    _uaTextController.selection = TextSelection.collapsed(offset: text.length);
    _isUpdatingUaProgrammatically = false;
  }

  void _resetToDefaults(BrowserProvider browser) {
    setState(() {
      _nameController.clear();
      _proxyMode = '关闭';
      _proxyHostController.clear();
      _proxyPortController.clear();
      _proxyUserController.clear();
      _proxyPassController.clear();
      _selectedUaMode = _inheritUaKey;
      _noImageSetting = _inheritNoImageKey;
      _muteSetting = _inheritNoImageKey;
      _scheduleMode = '关闭';
      _scheduleTimeController.text = '00:00:00';
      _scheduleMinutesController.text = '30';
      _scheduleRefreshBeforeRun = true;
      _errorText = null;
      _setUaTextProgrammatically(browser.currentUserAgentString);
    });
  }

  Future<void> _applySettings(BrowserProvider browser) async {
    if (_proxyMode == '自定义') {
      final host = _proxyHostController.text.trim();
      final portStr = _proxyPortController.text.trim();
      final port = int.tryParse(portStr);
      if (host.isEmpty || port == null || port < 1 || port > 65535) {
        setState(() {
          _errorText = '请填写有效的自定义代理 IP/域名与端口 (1-65535)';
        });
        return;
      }
    }

    final uaInput = _uaTextController.text.trim();
    String? finalUa;
    if (_selectedUaMode == _inheritUaKey) {
      finalUa = (uaInput.isEmpty || uaInput == browser.currentUserAgentString)
          ? null
          : uaInput;
    } else if (_selectedUaMode == 'Mobile' ||
        _selectedUaMode == 'Tablet' ||
        _selectedUaMode == 'Desktop') {
      final presetStr = browser.getUserAgentString(_selectedUaMode);
      finalUa = (uaInput.isEmpty || uaInput == presetStr)
          ? _selectedUaMode
          : uaInput;
    } else {
      finalUa = (uaInput.isEmpty || uaInput == browser.currentUserAgentString)
          ? null
          : uaInput;
    }

    final bool? finalNoImageMode = _noImageSetting == '开启'
        ? true
        : (_noImageSetting == '关闭' ? false : null);
    final bool? finalMuteMode =
        _muteSetting == '开启' ? true : (_muteSetting == '关闭' ? false : null);

    int delayMins = int.tryParse(_scheduleMinutesController.text.trim()) ?? 30;
    if (_scheduleMode == '每日定时') {
      if (BrowserTab.computeNextDailyTrigger(
            _scheduleTimeController.text,
            DateTime.now(),
          ) ==
          null) {
        setState(() {
          _errorText = '请输入有效的每日定时时间（格式 HH:mm 或 HH:mm:ss）';
        });
        return;
      }
    } else if (_scheduleMode == '倒计时') {
      if (delayMins < 1 || delayMins > 1440) {
        setState(() {
          _errorText = '请输入有效的倒计时分钟数 (1 - 1440)';
        });
        return;
      }
    }

    if (!_hasValidTab || _targetTab == null) {
      if (mounted) Navigator.pop(context, false);
      return;
    }
    final latestIndex = browser.tabs.indexOf(_targetTab);
    if (latestIndex == -1) {
      if (mounted) Navigator.pop(context, false);
      return;
    }

    ScriptProvider? scriptProvider;
    try {
      scriptProvider = Provider.of<ScriptProvider>(context, listen: false);
    } catch (_) {}

    await browser.updateTabCustomSettings(
      latestIndex,
      _nameController.text,
      finalUa,
      proxyMode: _proxyMode,
      proxyHost: _proxyMode == '自定义' ? _proxyHostController.text.trim() : '',
      proxyPort: _proxyMode == '自定义' ? _proxyPortController.text.trim() : '',
      proxyUsername:
          _proxyMode == '自定义' ? _proxyUserController.text.trim() : '',
      proxyPassword: _proxyMode == '自定义' ? _proxyPassController.text : '',
      noImageMode: finalNoImageMode,
      updateNoImageMode: true,
      isMuted: finalMuteMode,
      updateMuteMode: true,
      scheduleMode: _scheduleMode,
      scheduleTimeText: _scheduleTimeController.text.trim(),
      scheduleDelayMinutes: delayMins,
      scheduleRefreshBeforeRun: _scheduleRefreshBeforeRun,
      updateSchedule: true,
      onScheduleTrigger: scriptProvider == null
          ? null
          : (t) => scriptProvider!.triggerScheduledExecution(t, browser.tabs),
      reloadIfNeeded: true,
    );

    if (mounted) {
      Navigator.pop(context, true);
    }
  }

  Widget _buildHelpButton(
      String message, Color fillColor, Color borderColor, Color labelColor) {
    return Tooltip(
      message: message,
      triggerMode: TooltipTriggerMode.tap,
      preferBelow: true,
      child: Container(
        width: 32,
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: fillColor,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: borderColor),
        ),
        child: Text(
          '?',
          style: TextStyle(
            color: labelColor,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final browser = context.watch<BrowserProvider>();
    final isDark = browser.isDarkMode;
    final theme = AppDialogTheme.of(context, isDarkOverride: isDark);
    final bgColor = theme.surfaceBg;
    final headerBg = theme.headerBg;
    final textColor = theme.textPrimary;
    final labelColor = theme.textSecondary;
    final hintColor = isDark ? Colors.white38 : Colors.black38;
    final inputFill = theme.inputBg;
    final dropdownBg = isDark ? const Color(0xFF2C313A) : Colors.white;
    final borderColor = theme.borderColor;
    final buttonBg =
        isDark ? const Color(0xFF3E444E) : const Color(0xFFEAECEF);

    final globalPresetText = switch (browser.userAgent) {
      'Mobile' => '手机',
      'Tablet' => '平板',
      _ => '电脑',
    };

    return Dialog(
      backgroundColor: bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppDialogTheme.dialogRadius),
        side: BorderSide(color: borderColor),
      ),
      child: Container(
        width: 440,
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.85,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 顶部标题栏
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: headerBg,
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(12),
                  topRight: Radius.circular(12),
                ),
                border: Border(bottom: BorderSide(color: borderColor)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '窗口设置',
                    style: TextStyle(
                      color: textColor,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close, color: labelColor, size: 20),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    splashRadius: 20,
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),

            // 表单内容区
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 1. 窗口名称
                    Row(
                      children: [
                        SizedBox(
                          width: 96,
                          child: Text(
                            '窗口名称',
                            style: TextStyle(color: textColor, fontSize: 14),
                          ),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _nameController,
                            style: TextStyle(color: textColor, fontSize: 14),
                            decoration: InputDecoration(
                              hintText: '选填，默认显示网页标题',
                              hintStyle:
                                  TextStyle(color: hintColor, fontSize: 13),
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 10),
                              filled: true,
                              fillColor: inputFill,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide(color: borderColor),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide(color: borderColor),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide:
                                    const BorderSide(color: Colors.blue),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),

                    // 2. 代理服务器
                    Row(
                      children: [
                        SizedBox(
                          width: 96,
                          child: Text(
                            '代理服务器',
                            style: TextStyle(color: textColor, fontSize: 14),
                          ),
                        ),
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            value: _proxyMode,
                            isExpanded: true,
                            dropdownColor: dropdownBg,
                            style: TextStyle(color: textColor, fontSize: 14),
                            decoration: InputDecoration(
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 10),
                              filled: true,
                              fillColor: inputFill,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide(color: borderColor),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide(color: borderColor),
                              ),
                            ),
                            items: const [
                              DropdownMenuItem(value: '关闭', child: Text('关闭')),
                              DropdownMenuItem(
                                  value: 'wap代理', child: Text('wap代理')),
                              DropdownMenuItem(value: '自定义', child: Text('自定义')),
                            ],
                            onChanged: (val) {
                              if (val != null) {
                                setState(() {
                                  _proxyMode = val;
                                  _errorText = null;
                                });
                              }
                            },
                          ),
                        ),
                      ],
                    ),

                    if (_proxyMode == 'wap代理') ...[
                      const SizedBox(height: 8),
                      Padding(
                        padding: const EdgeInsets.only(left: 96),
                        child: Text(
                          '将使用默认 WAP 网关代理: 10.0.0.172:80',
                          style: TextStyle(color: labelColor, fontSize: 12),
                        ),
                      ),
                    ],

                    if (_proxyMode == '自定义') ...[
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: _proxyHostController,
                              style: TextStyle(color: textColor, fontSize: 14),
                              decoration: InputDecoration(
                                hintText: '0.0.0.0',
                                hintStyle:
                                    TextStyle(color: hintColor, fontSize: 13),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 10),
                                filled: true,
                                fillColor: inputFill,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: borderColor),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: borderColor),
                                ),
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Text(
                              ':',
                              style: TextStyle(
                                color: textColor,
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          Expanded(
                            flex: 2,
                            child: TextField(
                              controller: _proxyPortController,
                              keyboardType: TextInputType.number,
                              inputFormatters: [
                                FilteringTextInputFormatter.digitsOnly,
                              ],
                              style: TextStyle(color: textColor, fontSize: 14),
                              decoration: InputDecoration(
                                hintText: '端口',
                                hintStyle:
                                    TextStyle(color: hintColor, fontSize: 13),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 10),
                                filled: true,
                                fillColor: inputFill,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: borderColor),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: borderColor),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          _buildHelpButton(
                            '输入代理服务器 IP/域名和端口，如 127.0.0.1 : 8080',
                            buttonBg,
                            borderColor,
                            textColor,
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _proxyUserController,
                              style: TextStyle(color: textColor, fontSize: 13),
                              decoration: InputDecoration(
                                hintText: '选填,代理的登录',
                                hintStyle:
                                    TextStyle(color: hintColor, fontSize: 12),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 10),
                                filled: true,
                                fillColor: inputFill,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: borderColor),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: borderColor),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              controller: _proxyPassController,
                              style: TextStyle(color: textColor, fontSize: 13),
                              decoration: InputDecoration(
                                hintText: '选填,代理的密码',
                                hintStyle:
                                    TextStyle(color: hintColor, fontSize: 12),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 10),
                                filled: true,
                                fillColor: inputFill,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: borderColor),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  borderSide: BorderSide(color: borderColor),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          _buildHelpButton(
                            '如果这个代理需要用户名密码校验，在这里输入',
                            buttonBg,
                            borderColor,
                            textColor,
                          ),
                        ],
                      ),
                    ],

                    const SizedBox(height: 16),

                    // 3. 浏览器标识(UA)（默认继承总设置，可切换预设或直接自定义修改）
                    Row(
                      children: [
                        Text(
                          '浏览器标识(UA)',
                          style: TextStyle(color: textColor, fontSize: 14),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            value: _selectedUaMode,
                            isExpanded: true,
                            dropdownColor: dropdownBg,
                            style: TextStyle(color: textColor, fontSize: 13),
                            decoration: InputDecoration(
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 10),
                              filled: true,
                              fillColor: inputFill,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide(color: borderColor),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide(color: borderColor),
                              ),
                            ),
                            items: [
                              DropdownMenuItem(
                                value: _inheritUaKey,
                                child: Text('继承总设置 ($globalPresetText)',
                                    overflow: TextOverflow.ellipsis),
                              ),
                              const DropdownMenuItem(
                                value: 'Mobile',
                                child: Text('手机 (Mobile)'),
                              ),
                              const DropdownMenuItem(
                                value: 'Tablet',
                                child: Text('平板 (Tablet)'),
                              ),
                              const DropdownMenuItem(
                                value: 'Desktop',
                                child: Text('电脑 (Desktop)'),
                              ),
                              const DropdownMenuItem(
                                value: _customUaKey,
                                child: Text('自定义'),
                              ),
                            ],
                            onChanged: (val) {
                              if (val == null) return;
                              setState(() {
                                _selectedUaMode = val;
                                if (val == _inheritUaKey) {
                                  _setUaTextProgrammatically(
                                      browser.currentUserAgentString);
                                } else if (val != _customUaKey) {
                                  _setUaTextProgrammatically(
                                      browser.getUserAgentString(val));
                                }
                              });
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        _buildHelpButton(
                          '默认继承浏览器总设置中的 UA；可切换设备预设或直接在下方修改自定义 User-Agent',
                          buttonBg,
                          borderColor,
                          textColor,
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _uaTextController,
                      style: TextStyle(color: textColor, fontSize: 12.5),
                      minLines: 1,
                      maxLines: 3,
                      onChanged: (value) {
                        if (_isUpdatingUaProgrammatically) return;
                        final trimmed = value.trim();
                        if (_selectedUaMode != _customUaKey) {
                          final expected = _selectedUaMode == _inheritUaKey
                              ? browser.currentUserAgentString
                              : browser.getUserAgentString(_selectedUaMode);
                          if (trimmed != expected) {
                            setState(() {
                              _selectedUaMode = _customUaKey;
                            });
                          }
                        }
                      },
                      decoration: InputDecoration(
                        hintText: '输入自定义浏览器标识 (UA)',
                        hintStyle: TextStyle(color: hintColor, fontSize: 12.5),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 10),
                        filled: true,
                        fillColor: inputFill,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: borderColor),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: borderColor),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: const BorderSide(color: Colors.blue),
                        ),
                      ),
                    ),

                    const SizedBox(height: 16),

                    // 4. 无图模式覆盖（单标签省流与提速）
                    Row(
                      children: [
                        Text(
                          '无图模式',
                          style: TextStyle(
                            color: labelColor,
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(width: 8),
                        _buildHelpButton(
                          '跟随总设置：沿用浏览器设置中的全局无图开关。\n开启：仅当前标签页强制屏蔽图片加载，配合极速模式可明显提速并节省内存与流量。\n关闭：即使全局开启无图，本标签仍正常显示图片。',
                          buttonBg,
                          borderColor,
                          labelColor,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    DropdownButtonFormField<String>(
                      value: _noImageSetting,
                      dropdownColor: bgColor,
                      style: TextStyle(color: textColor, fontSize: 13),
                      decoration: InputDecoration(
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 10),
                        filled: true,
                        fillColor: inputFill,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: borderColor),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: borderColor),
                        ),
                      ),
                      items: [
                        DropdownMenuItem(
                          value: _inheritNoImageKey,
                          child: Text(
                            '跟随总设置（当前：${browser.isNoImageMode ? "开启" : "关闭"}）',
                          ),
                        ),
                        const DropdownMenuItem(
                          value: '开启',
                          child: Text('开启（当前标签无图省流）'),
                        ),
                        const DropdownMenuItem(
                          value: '关闭',
                          child: Text('关闭（当前标签正常加载图片）'),
                        ),
                      ],
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() {
                          _noImageSetting = value;
                        });
                      },
                    ),

                    const SizedBox(height: 16),

                    // 5. 静音模式覆盖
                    Row(
                      children: [
                        Text(
                          '静音模式',
                          style: TextStyle(
                            color: labelColor,
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(width: 8),
                        _buildHelpButton(
                          '控制当前窗口网页音频/视频是否强制静音（可覆盖全局静音设置）。',
                          buttonBg,
                          borderColor,
                          labelColor,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    DropdownButtonFormField<String>(
                      value: _muteSetting,
                      dropdownColor: dropdownBg,
                      style: TextStyle(color: textColor, fontSize: 13),
                      decoration: InputDecoration(
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 10),
                        filled: true,
                        fillColor: inputFill,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: borderColor),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: borderColor),
                        ),
                      ),
                      items: [
                        DropdownMenuItem(
                          value: _inheritNoImageKey,
                          child: Text(
                            '跟随总设置（当前：${browser.isGlobalMuted ? "开启" : "关闭"}）',
                          ),
                        ),
                        const DropdownMenuItem(
                          value: '开启',
                          child: Text('开启（强制静音此标签页）'),
                        ),
                        const DropdownMenuItem(
                          value: '关闭',
                          child: Text('关闭（允许播放声音）'),
                        ),
                      ],
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() => _muteSetting = value);
                      },
                    ),

                    const SizedBox(height: 16),

                    // 6. 定时计划任务（配合保活与时间对比实现无人值守开跑）
                    Row(
                      children: [
                        Text(
                          '定时计划任务',
                          style: TextStyle(
                            color: labelColor,
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(width: 8),
                        _buildHelpButton(
                          '到达预设时刻或倒计时结束时，自动触发本窗口当前绑定的自动化脚本列表。',
                          buttonBg,
                          borderColor,
                          labelColor,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    DropdownButtonFormField<String>(
                      value: _scheduleMode,
                      dropdownColor: dropdownBg,
                      style: TextStyle(color: textColor, fontSize: 13),
                      decoration: InputDecoration(
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 10),
                        filled: true,
                        fillColor: inputFill,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: borderColor),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: borderColor),
                        ),
                      ),
                      items: const [
                        DropdownMenuItem(value: '关闭', child: Text('关闭定时启动')),
                        DropdownMenuItem(
                            value: '每日定时', child: Text('每日定时 (指定 HH:mm:ss)')),
                        DropdownMenuItem(
                            value: '倒计时', child: Text('倒计时 (N 分钟后开跑)')),
                      ],
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() => _scheduleMode = value);
                      },
                    ),

                    if (_scheduleMode != '关闭') ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: inputFill,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: borderColor),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (_scheduleMode == '每日定时')
                              Row(
                                children: [
                                  SizedBox(
                                    width: 78,
                                    child: Text(
                                      '触发时刻',
                                      style: TextStyle(
                                          color: labelColor, fontSize: 12.5),
                                    ),
                                  ),
                                  Expanded(
                                    child: TextField(
                                      controller: _scheduleTimeController,
                                      style: TextStyle(
                                          color: textColor, fontSize: 13),
                                      decoration: InputDecoration(
                                        isDense: true,
                                        hintText: '00:00:00',
                                        hintStyle: TextStyle(
                                            color: hintColor, fontSize: 12),
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                                horizontal: 10, vertical: 8),
                                        border: OutlineInputBorder(
                                          borderRadius:
                                              BorderRadius.circular(6),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              )
                            else
                              Row(
                                children: [
                                  SizedBox(
                                    width: 78,
                                    child: Text(
                                      '延时分钟',
                                      style: TextStyle(
                                          color: labelColor, fontSize: 12.5),
                                    ),
                                  ),
                                  Expanded(
                                    child: TextField(
                                      controller: _scheduleMinutesController,
                                      keyboardType: TextInputType.number,
                                      inputFormatters: [
                                        FilteringTextInputFormatter.digitsOnly,
                                      ],
                                      style: TextStyle(
                                          color: textColor, fontSize: 13),
                                      decoration: InputDecoration(
                                        isDense: true,
                                        suffixText: '分钟',
                                        hintText: '30',
                                        hintStyle: TextStyle(
                                            color: hintColor, fontSize: 12),
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                                horizontal: 10, vertical: 8),
                                        border: OutlineInputBorder(
                                          borderRadius:
                                              BorderRadius.circular(6),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            const SizedBox(height: 6),
                            SwitchListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                '触发前先刷新页面',
                                style:
                                    TextStyle(color: textColor, fontSize: 12.5),
                              ),
                              subtitle: Text(
                                '确保签到页或活动页处于最新状态后再执行脚本',
                                style:
                                    TextStyle(color: labelColor, fontSize: 11),
                              ),
                              value: _scheduleRefreshBeforeRun,
                              onChanged: (v) => setState(
                                  () => _scheduleRefreshBeforeRun = v),
                            ),
                          ],
                        ),
                      ),
                    ],

                    if (_errorText != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        _errorText!,
                        style: const TextStyle(
                            color: Colors.redAccent, fontSize: 12),
                      ),
                    ],
                  ],
                ),
              ),
            ),

            // 底部双按钮栏：恢复默认 | ✓ 应用(窗口N)
            Container(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: borderColor)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 40,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: buttonBg,
                          foregroundColor: textColor,
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ),
                        onPressed: () => _resetToDefaults(browser),
                        child: const Text(
                          '恢复默认',
                          style: TextStyle(fontSize: 14),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: SizedBox(
                      height: 40,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: buttonBg,
                          foregroundColor: textColor,
                          elevation: 0,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6),
                          ),
                        ),
                        onPressed: () => _applySettings(browser),
                        icon: Icon(
                          Icons.check,
                          size: 18,
                          color: isDark
                              ? Colors.greenAccent
                              : Colors.green.shade700,
                        ),
                        label: Text(
                          '应用(窗口${widget.tabIndex + 1})',
                          style: const TextStyle(fontSize: 14),
                          overflow: TextOverflow.ellipsis,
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
