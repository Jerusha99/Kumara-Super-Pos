import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/settings_provider.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../theme/app_typography.dart';

/// A nav group: several screens under one section title.
class SidebarSection {
  const SidebarSection(this.title, this.indices);

  final String title;

  /// Stable indices into the shell's screen list (`_adminNavLabels` /
  /// `_cashierNavLabels`), so the sidebar never renames or reorders screens.
  final List<int> indices;
}

/// The navigation rail for the POS shell.
///
/// Styled in the crisp white + emerald pill aesthetic: pure white sidebar with
/// hairline right border, solid emerald pill for the active screen, soft mint
/// hover states, user pill chip(s) and logout at the bottom.
class AppSidebar extends StatelessWidget {
  const AppSidebar({
    super.key,
    required this.isAdmin,
    required this.labels,
    required this.icons,
    required this.selectedIndex,
    required this.onSelect,
    required this.collapsed,
    required this.onToggleCollapsed,
    this.userName,
    this.onLogout,
  });

  final bool isAdmin;
  final List<String> labels;
  final List<IconData> icons;
  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final bool collapsed;
  final VoidCallback onToggleCollapsed;
  final String? userName;
  final VoidCallback? onLogout;

  /// ---- Single source of truth for the shell's screens ----
  static const adminLabels = <String>[
    'Dashboard',
    'POS',
    'Inventory',
    'GRN',
    'Batches',
    'Expiry',
    'Purchase Orders',
    'Suppliers',
    'Supplier Returns',
    'Refunds',
    'Customers',
    'Expenses',
    'Wastage',
    'Production',
    'Reload',
    'Reports',
    'Settings',
    'Shopping Bags',
    'Activity Log',
    'Sales by Day',
  ];

  static const adminIcons = <IconData>[
    Icons.grid_view_rounded,
    Icons.point_of_sale_rounded,
    Icons.inventory_2_outlined,
    Icons.assignment_turned_in_outlined,
    Icons.layers_outlined,
    Icons.event_busy_outlined,
    Icons.local_shipping_outlined,
    Icons.storefront_outlined,
    Icons.assignment_return_outlined,
    Icons.replay_circle_filled_outlined,
    Icons.people_outline_rounded,
    Icons.receipt_long_outlined,
    Icons.delete_outline_rounded,
    Icons.factory_outlined,
    Icons.sim_card_outlined,
    Icons.bar_chart_rounded,
    Icons.settings_outlined,
    Icons.shopping_bag_outlined,
    Icons.history_rounded,
    Icons.calendar_month_outlined,
  ];

  /// The cashier's menu. Activity Log and Sales by Day are deliberately absent.
  static const cashierLabels = <String>[
    'Dashboard',
    'POS',
    'Bills',
    'Inventory',
    'GRN',
    'Expiry',
    'Refunds',
    'Expenses',
    'Reload',
    'Wastage',
    'Profile',
  ];

  static const cashierIcons = <IconData>[
    Icons.grid_view_rounded,
    Icons.point_of_sale_rounded,
    Icons.receipt_long_outlined,
    Icons.inventory_2_outlined,
    Icons.assignment_turned_in_outlined,
    Icons.event_busy_outlined,
    Icons.replay_circle_filled_outlined,
    Icons.receipt_outlined,
    Icons.sim_card_outlined,
    Icons.delete_outline_rounded,
    Icons.person_outline_rounded,
  ];

  /// Admin screen groups. Indices into [adminLabels].
  static const adminSections = <SidebarSection>[
    SidebarSection('Dashboard', [0]),
    SidebarSection('Sales', [1, 7, 8, 10, 9]),
    SidebarSection('Inventory', [2, 3, 4, 5, 6, 13, 17]),
    SidebarSection('Finance', [11, 12, 14, 15, 19]),
    SidebarSection('System', [16, 18]),
  ];

  /// Cashier screen groups. Indices into [cashierLabels].
  static const cashierSections = <SidebarSection>[
    SidebarSection('Dashboard', [0]),
    SidebarSection('Sales', [1, 2, 6]),
    SidebarSection('Inventory', [3, 4, 5]),
    SidebarSection('Finance', [7, 8, 9]),
    SidebarSection('Account', [10]),
  ];

  /// True when [sections] lists every index `0..count-1` exactly once.
  static bool coversEveryScreen(List<SidebarSection> sections, int count) {
    final seen = <int>[for (final s in sections) ...s.indices];
    if (seen.length != count) return false;
    final unique = seen.toSet();
    if (unique.length != count) return false;
    for (var i = 0; i < count; i++) {
      if (!unique.contains(i)) return false;
    }
    return true;
  }

  static List<SidebarSection> sectionsFor(bool isAdmin) {
    assert(
      coversEveryScreen(
        isAdmin ? adminSections : cashierSections,
        (isAdmin ? adminLabels : cashierLabels).length,
      ),
      'Sidebar groups must cover every screen index exactly once.',
    );
    return isAdmin ? adminSections : cashierSections;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = context.typography;
    final sections = AppSidebar.sectionsFor(isAdmin);

    return Container(
      width: collapsed ? AppSizes.sidebarCollapsed : AppSizes.sidebarExpanded,
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(right: BorderSide(color: colors.border)),
      ),
      child: Column(
        children: [
          _SidebarHeader(collapsed: collapsed),
          const SizedBox(height: AppSpacing.xxs),
          Expanded(
            child: ListView(
              padding: EdgeInsets.symmetric(
                vertical: AppSpacing.xs,
                horizontal: collapsed ? AppSpacing.xs : AppSpacing.sm,
              ),
              children: [
                for (final section in sections) ...[
                  if (!collapsed)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.sm,
                        AppSpacing.sm,
                        AppSpacing.sm,
                        AppSpacing.xxs,
                      ),
                      child: Text(
                        section.title.toUpperCase(),
                        style: typography.overline.copyWith(
                          color: colors.textTertiary,
                          letterSpacing: 1.0,
                          fontSize: 10,
                        ),
                      ),
                    ),
                  for (final index in section.indices)
                    _SidebarItem(
                      label: labels[index],
                      icon: icons[index],
                      selected: index == selectedIndex,
                      collapsed: collapsed,
                      onTap: () => onSelect(index),
                    ),
                ],
              ],
            ),
          ),
          if (userName != null && userName!.trim().isNotEmpty) ...[
            Padding(
              padding: EdgeInsets.fromLTRB(
                collapsed ? AppSpacing.xs : AppSpacing.sm,
                AppSpacing.xs,
                collapsed ? AppSpacing.xs : AppSpacing.sm,
                AppSpacing.xxs,
              ),
              child: _SidebarUserPill(
                name: userName!.trim(),
                isAdmin: isAdmin,
                collapsed: collapsed,
              ),
            ),
          ],
          Container(
            height: 1,
            margin: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            color: colors.border,
          ),
          Padding(
            padding: EdgeInsets.symmetric(
              horizontal: collapsed ? AppSpacing.xs : AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            child: Column(
              children: [
                if (onLogout != null)
                  _SidebarItem(
                    label: 'Logout',
                    icon: Icons.logout_rounded,
                    selected: false,
                    collapsed: collapsed,
                    onTap: onLogout!,
                    isDestructive: true,
                  ),
                _SidebarItem(
                  label: collapsed ? 'Expand' : 'Collapse',
                  icon: collapsed
                      ? Icons.keyboard_double_arrow_right_rounded
                      : Icons.keyboard_double_arrow_left_rounded,
                  selected: false,
                  collapsed: collapsed,
                  onTap: onToggleCollapsed,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SidebarHeader extends StatelessWidget {
  const _SidebarHeader({required this.collapsed});

  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = context.typography;
    final shopName = context.select<SettingsProvider, String>(
      (s) => s.settings.shopName.trim(),
    );
    final displayTitle = shopName.isEmpty ? 'SUPER POS' : shopName;

    return SizedBox(
      height: AppSizes.topBarHeight + 8,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: collapsed ? AppSpacing.sm : AppSpacing.md,
        ),
        child: Row(
          mainAxisAlignment:
              collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: colors.primarySoft,
                shape: BoxShape.circle,
                border: Border.all(
                  color: colors.primary.withValues(alpha: 0.25),
                  width: 1.5,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Image.asset(
                'assets/images/new_shop_logo.png',
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Icon(
                  Icons.storefront_rounded,
                  size: 20,
                  color: colors.onPrimarySoft,
                ),
              ),
            ),
            if (!collapsed) ...[
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      displayTitle.toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: typography.title.copyWith(
                        color: colors.textPrimary,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.3,
                        fontSize: 13.5,
                      ),
                    ),
                    Text(
                      'Supermarket POS',
                      style: typography.caption.copyWith(
                        color: colors.textTertiary,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SidebarUserPill extends StatelessWidget {
  const _SidebarUserPill({
    required this.name,
    required this.isAdmin,
    required this.collapsed,
  });

  final String name;
  final bool isAdmin;
  final bool collapsed;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = context.typography;
    final initials = name
        .split(' ')
        .where((w) => w.isNotEmpty)
        .take(2)
        .map((w) => w[0].toUpperCase())
        .join();

    return Tooltip(
      message: '$name (${isAdmin ? 'Admin' : 'Cashier'})',
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: collapsed ? 4 : 8,
          vertical: 6,
        ),
        decoration: BoxDecoration(
          color: colors.surfaceMuted,
          borderRadius: AppRadius.pillRadius,
          border: Border.all(color: colors.border),
        ),
        child: Row(
          mainAxisAlignment:
              collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
          children: [
            Container(
              width: 30,
              height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: colors.primarySoft,
                shape: BoxShape.circle,
              ),
              child: Text(
                initials.isEmpty ? '?' : initials,
                style: typography.caption.copyWith(
                  color: colors.onPrimarySoft,
                  fontWeight: FontWeight.w700,
                  fontSize: 11,
                ),
              ),
            ),
            if (!collapsed) ...[
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: typography.bodyStrong.copyWith(
                        fontSize: 12.5,
                        color: colors.textPrimary,
                      ),
                    ),
                    Text(
                      isAdmin ? 'Administrator' : 'Cashier',
                      style: typography.caption.copyWith(
                        fontSize: 10.5,
                        color: colors.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SidebarItem extends StatefulWidget {
  const _SidebarItem({
    required this.label,
    required this.icon,
    required this.selected,
    required this.collapsed,
    required this.onTap,
    this.isDestructive = false,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final bool collapsed;
  final VoidCallback onTap;
  final bool isDestructive;

  @override
  State<_SidebarItem> createState() => _SidebarItemState();
}

class _SidebarItemState extends State<_SidebarItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = context.typography;

    final selected = widget.selected;
    final collapsed = widget.collapsed;
    final destructive = widget.isDestructive;

    final bg = selected
        ? colors.primary
        : (_hovered
            ? (destructive ? colors.dangerSoft : colors.primarySoft.withValues(alpha: 0.55))
            : Colors.transparent);

    final fg = selected
        ? colors.onPrimary
        : (destructive && _hovered
            ? colors.danger
            : (_hovered ? colors.onPrimarySoft : colors.textSecondary));

    final iconColor = selected
        ? colors.onPrimary
        : (destructive
            ? colors.danger
            : (_hovered ? colors.primary : colors.primary.withValues(alpha: 0.85)));

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Tooltip(
        message: collapsed ? widget.label : '',
        waitDuration: const Duration(milliseconds: 400),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: AppMotion.fast,
            curve: AppMotion.enter,
            height: 42,
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: EdgeInsets.symmetric(
              horizontal: collapsed ? 0 : 14,
            ),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: AppRadius.pillRadius,
              boxShadow: selected && !colors.isDark
                  ? [
                      BoxShadow(
                        color: colors.primary.withValues(alpha: 0.28),
                        blurRadius: 10,
                        offset: const Offset(0, 4),
                      ),
                    ]
                  : null,
            ),
            child: Row(
              mainAxisAlignment: collapsed
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.start,
              children: [
                Icon(widget.icon, size: 19, color: iconColor),
                if (!collapsed) ...[
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: (selected ? typography.bodyStrong : typography.body)
                          .copyWith(
                        color: fg,
                        fontSize: 13.5,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}