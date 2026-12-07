import 'package:flutter/material.dart';

/// 全局统一弹窗与组件视觉规范令牌（自动适配日间 / 夜间模式）
class AppDialogTheme {
  final bool isDark;
  final Color surfaceBg;
  final Color headerBg;
  final Color cardBg;
  final Color inputBg;
  final Color textPrimary;
  final Color textSecondary;
  final Color borderColor;
  final Color accent;
  final Color accentSoft;

  const AppDialogTheme._({
    required this.isDark,
    required this.surfaceBg,
    required this.headerBg,
    required this.cardBg,
    required this.inputBg,
    required this.textPrimary,
    required this.textSecondary,
    required this.borderColor,
    required this.accent,
    required this.accentSoft,
  });

  factory AppDialogTheme.of(BuildContext context, {bool? isDarkOverride}) {
    final isDark =
        isDarkOverride ?? (Theme.of(context).brightness == Brightness.dark);
    if (isDark) {
      return AppDialogTheme._(
        isDark: true,
        surfaceBg: const Color(0xFF1E222A),
        headerBg: const Color(0xFF252A34),
        cardBg: const Color(0xFF282D37),
        inputBg: const Color(0xFF313744),
        textPrimary: Colors.white,
        textSecondary: Colors.white70,
        borderColor: Colors.white.withValues(alpha: 0.12),
        accent: Colors.blueAccent,
        accentSoft: Colors.blueAccent.withValues(alpha: 0.16),
      );
    }
    return AppDialogTheme._(
      isDark: false,
      surfaceBg: Colors.white,
      headerBg: const Color(0xFFF6F8FA),
      cardBg: const Color(0xFFF7F8FA),
      inputBg: const Color(0xFFEEF1F5),
      textPrimary: const Color(0xFF1F2329),
      textSecondary: const Color(0xFF646A73),
      borderColor: Colors.black.withValues(alpha: 0.10),
      accent: const Color(0xFF1677FF),
      accentSoft: const Color(0xFF1677FF).withValues(alpha: 0.10),
    );
  }

  static const double dialogRadius = 16.0;
  static const double cardRadius = 12.0;
  static const double inputRadius = 10.0;

  /// 构建统一风格弹窗标题栏
  Widget buildHeader(
    BuildContext context, {
    required String title,
    IconData? icon,
    Color? iconColor,
    Widget? leadingBadge,
    String? subtitle,
    List<Widget>? trailingActions,
  }) {
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 14, 10, 14),
      decoration: BoxDecoration(
        color: headerBg,
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(dialogRadius)),
        border: Border(bottom: BorderSide(color: borderColor)),
      ),
      child: Row(
        children: [
          if (leadingBadge != null) ...[
            leadingBadge,
            const SizedBox(width: 8),
          ] else if (icon != null) ...[
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                color: (iconColor ?? accent).withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, size: 18, color: iconColor ?? accent),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (subtitle != null && subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: textSecondary, fontSize: 11.5),
                  ),
                ],
              ],
            ),
          ),
          if (trailingActions != null) ...trailingActions,
          IconButton(
            icon: Icon(Icons.close, color: textSecondary, size: 20),
            splashRadius: 20,
            onPressed: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  }

  /// 构建微型状态胶囊标签（用于地址栏及窗口列表状态指示）
  static Widget buildMiniCapsule({
    required String label,
    required Color color,
    IconData? icon,
    VoidCallback? onTap,
  }) {
    final child = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.22),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.55), width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 10.5, color: Colors.white),
            const SizedBox(width: 2.5),
          ],
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 10,
              fontWeight: FontWeight.w600,
              height: 1.1,
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return child;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: child,
    );
  }
}
