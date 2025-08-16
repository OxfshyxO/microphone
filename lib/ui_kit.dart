import 'package:flutter/material.dart';

/// 设计系统（UI Kit）：
/// - 统一间距、圆角、卡片样式
/// - 复用 Section 容器，减少页面样式分散
/// - 所有注释使用中文

/// 统一的间距与圆角
class AppUI {
  AppUI._();
  static const double gap = 12; // 基础间距
  static const double radius = 14; // 卡片圆角
  static const EdgeInsets sectionPadding = EdgeInsets.all(16);
}

/// 页面分区卡片：带图标标题、右侧动作区、下方内容区
class Section extends StatelessWidget {
  const Section({
    super.key,
    required this.icon,
    required this.title,
    this.trailing,
    required this.child,
  this.onTap,
  this.expanded = true,
  });

  /// 左侧图标
  final IconData icon;
  /// 标题文本
  final String title;
  /// 右侧可选动作（例如按钮/开关）
  final Widget? trailing;
  /// 内容区
  final Widget child;
  /// 点击标题行（或左侧区域）时触发；用于折叠/展开
  final VoidCallback? onTap;
  /// 是否展开内容区
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppUI.radius)),
      child: Padding(
        padding: AppUI.sectionPadding,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                // 左侧标题区可点击（不覆盖右侧 trailing 的交互）
                Expanded(
                  child: InkWell(
                    // 仅当提供 onTap 时显示水波纹
                    onTap: onTap,
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          Icon(icon, color: cs.primary),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(title, style: Theme.of(context).textTheme.titleMedium),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: 8),
                  trailing!,
                ],
              ],
            ),
            // 展开/折叠的过渡：淡入淡出并带尺寸动画
            AnimatedCrossFade(
              firstChild: const SizedBox.shrink(),
              secondChild: Padding(
                padding: const EdgeInsets.only(top: 12),
                child: child,
              ),
              crossFadeState: expanded ? CrossFadeState.showSecond : CrossFadeState.showFirst,
              duration: const Duration(milliseconds: 200),
              sizeCurve: Curves.easeInOut,
            ),
          ],
        ),
      ),
    );
  }
}
