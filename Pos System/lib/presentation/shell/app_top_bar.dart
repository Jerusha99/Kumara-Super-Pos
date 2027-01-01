import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import '../../data/models/product_batch.dart';
import '../components/app_card.dart';
import '../components/status_badge.dart';
import '../providers/batch_provider.dart';
import '../providers/network_provider.dart';
import '../providers/product_provider.dart';
import '../theme/app_colors.dart';
import '../theme/app_tokens.dart';
import '../theme/app_typography.dart';

/// The shell's top bar: current screen title, LAN mode chip, stock alerts
/// bell, signed-in user and logout.
class AppTopBar extends StatefulWidget {
  const AppTopBar({
    super.key,
    required this.title,
    required this.userName,
    required this.isAdmin,
    required this.onLogout,
    required this.onOpenInventory,
    this.onOpenNetworkSettings,
  });

  /// Label of the screen currently shown in the content pane.
  final String title;
  final String userName;
  final bool isAdmin;
  final VoidCallback onLogout;

  /// Where to jump from the alerts panel when a stock row is tapped.
  final VoidCallback onOpenInventory;

  /// Navigates directly to Settings → Network (PC remote connection) when set.
  final VoidCallback? onOpenNetworkSettings;

  @override
  State<AppTopBar> createState() => _AppTopBarState();
}

class _AppTopBarState extends State<AppTopBar> {
  /// Expiring batches (null = not loaded yet, [] = none found).
  List<ProductBatch>? _expiring;
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    _loadExpiringBatches();
    // Keep the bell current without a restart: a GRN, a sale, or a LAN sync
    // pull is reflected within half a minute.
    _refreshTimer =
        Timer.periodic(const Duration(seconds: 30), (_) => _loadExpiringBatches());
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadExpiringBatches() async {
    if (!mounted) return;
    final expiring = await context.read<BatchProvider>().getExpiringBatches(30);
    if (!mounted) return;
    setState(() => _expiring = expiring);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = context.typography;

    return Container(
      height: AppSizes.topBarHeight,
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(bottom: BorderSide(color: colors.border)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              widget.title,
              style: typography.h3,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          const _TopBarClock(),
          const SizedBox(width: AppSpacing.xs),
          const _FullscreenButton(),
          const SizedBox(width: AppSpacing.xs),
          _AlertsBell(
            onOpenInventory: widget.onOpenInventory,
            expiringCount: _expiring?.length ?? 0,
            expiring: _expiring,
          ),
          const SizedBox(width: AppSpacing.xs),
          _NetworkIconButton(onTap: widget.onOpenNetworkSettings),
          const SizedBox(width: AppSpacing.xs),
          _UserChip(name: widget.userName, isAdmin: widget.isAdmin),
          const SizedBox(width: AppSpacing.xs),
          _LogoutButton(onLogout: widget.onLogout),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Compact live date & time for top-right corner
// ---------------------------------------------------------------------------

class _TopBarClock extends StatefulWidget {
  const _TopBarClock();

  @override
  State<_TopBarClock> createState() => _TopBarClockState();
}

class _TopBarClockState extends State<_TopBarClock> {
  static final DateFormat _timeFmt = DateFormat('hh:mm:ss a');
  static final DateFormat _dateFmt = DateFormat('EEE, d MMM yyyy');

  Timer? _timer;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = context.typography;
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: colors.surfaceMuted,
        borderRadius: AppRadius.pillRadius,
        border: Border.all(color: colors.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.schedule_rounded, size: 15, color: colors.primary),
          const SizedBox(width: 6),
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                _timeFmt.format(_now),
                style: typography.caption.copyWith(
                  color: colors.textPrimary,
                  fontWeight: FontWeight.w700,
                  fontSize: 11.5,
                  height: 1.05,
                  fontFeatures: AppType.tabular,
                ),
              ),
              Text(
                _dateFmt.format(_now),
                style: typography.caption.copyWith(
                  color: colors.textTertiary,
                  fontSize: 9.5,
                  height: 1.05,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Fullscreen toggle button (next to live Date & Time)
// ---------------------------------------------------------------------------

class _FullscreenButton extends StatefulWidget {
  const _FullscreenButton();

  @override
  State<_FullscreenButton> createState() => _FullscreenButtonState();
}

class _FullscreenButtonState extends State<_FullscreenButton> {
  bool _isFull = false;

  @override
  void initState() {
    super.initState();
    _syncState();
  }

  Future<void> _syncState() async {
    try {
      final full = await windowManager.isFullScreen();
      if (mounted) setState(() => _isFull = full);
    } catch (_) {}
  }

  Future<void> _toggle() async {
    try {
      final next = !(await windowManager.isFullScreen());
      await windowManager.setFullScreen(next);
      if (mounted) setState(() => _isFull = next);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Tooltip(
      message: _isFull ? 'Exit Full-Screen (F11)' : 'Full-Screen (F11)',
      child: InkWell(
        borderRadius: AppRadius.pillRadius,
        onTap: _toggle,
        child: Container(
          width: 38,
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: colors.surfaceMuted,
            shape: BoxShape.circle,
            border: Border.all(color: colors.border),
          ),
          child: Icon(
            _isFull ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
            size: 19,
            color: colors.textSecondary,
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Network status icon-only button (hover for details, click -> Settings -> Network)
// ---------------------------------------------------------------------------

class _NetworkIconButton extends StatelessWidget {
  const _NetworkIconButton({this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Consumer<NetworkProvider>(
      builder: (context, network, _) {
        final (color, icon, shortState) = switch (network.mode) {
          NetworkMode.server => (
              network.serverRunning ? colors.success : colors.warning,
              Icons.dns_rounded,
              network.serverRunning
                  ? 'Connected · Server running'
                  : 'Not ready · Server stopped',
            ),
          NetworkMode.client => switch (network.connectState) {
              ClientConnectState.connected => (
                  colors.success,
                  Icons.wifi_rounded,
                  'Connected',
                ),
              ClientConnectState.connecting => (
                  colors.warning,
                  Icons.wifi_find_rounded,
                  'Connecting…',
                ),
              ClientConnectState.offline => (
                  colors.danger,
                  Icons.wifi_off_rounded,
                  'Connection lost',
                ),
              ClientConnectState.idle => (
                  colors.warning,
                  Icons.signal_wifi_bad_rounded,
                  'No signal',
                ),
            },
          NetworkMode.standalone => (
              colors.textTertiary,
              Icons.computer_rounded,
              'Not set up (Standalone mode)',
            ),
        };

        final address = network.mode == NetworkMode.server
            ? network.serverLocalAddress
            : network.serverUrl;
        final tooltipLines = [
          'Remote PC Connection: $shortState',
          if (network.statusLabel.trim().isNotEmpty) network.statusLabel.trim(),
          if (address != null && address.trim().isNotEmpty) address.trim(),
          onTap != null
              ? 'Click to open Network settings'
              : 'Ask an admin to configure Network settings',
        ];

        return Tooltip(
          message: tooltipLines.join('\n'),
          waitDuration: const Duration(milliseconds: 200),
          child: InkWell(
            borderRadius: AppRadius.pillRadius,
            onTap: onTap,
            child: Container(
              width: 38,
              height: 38,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: colors.softOf(color),
                shape: BoxShape.circle,
                border: Border.all(color: color.withValues(alpha: 0.4)),
              ),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Icon(icon, size: 18, color: color),
                  Positioned(
                    right: -2,
                    bottom: -2,
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                        border: Border.all(color: colors.surface, width: 1.5),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Stock alerts bell
// ---------------------------------------------------------------------------

class _AlertsBell extends StatelessWidget {
  const _AlertsBell({
    required this.onOpenInventory,
    required this.expiring,
    required this.expiringCount,
  });

  final VoidCallback onOpenInventory;
  final List<ProductBatch>? expiring;
  final int expiringCount;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final low = context.select<ProductProvider, int>(
      (p) => p.reorderCandidates.length,
    );
    final total = low + expiringCount;

    return Tooltip(
      message: total == 0 ? 'No alerts' : '$total alert${total == 1 ? '' : 's'}',
      child: InkWell(
        borderRadius: AppRadius.controlRadius,
        onTap: () => _showAlerts(context),
        child: Container(
          width: AppSizes.topBarHeight - 12,
          height: AppSizes.topBarHeight - 12,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: AppRadius.controlRadius,
          ),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Icon(
                total == 0 ? Icons.notifications_none : Icons.notifications,
                size: 22,
                color: total == 0 ? colors.textTertiary : colors.warning,
              ),
              if (total > 0)
                Positioned(
                  top: -2,
                  right: -4,
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 16),
                    height: 16,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: colors.danger,
                      borderRadius: AppRadius.pillRadius,
                    ),
                    child: Text(
                      '$total',
                      style: context.typography.caption.copyWith(
                        color: colors.surface,
                        fontWeight: FontWeight.w700,
                        fontSize: 9,
                        fontFeatures: AppType.tabular,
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

  void _showAlerts(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (_) => _AlertsDialog(
        expiring: expiring ?? const [],
        onOpenInventory: onOpenInventory,
      ),
    );
  }
}

class _AlertsDialog extends StatelessWidget {
  const _AlertsDialog({required this.expiring, required this.onOpenInventory});

  final List<ProductBatch> expiring;
  final VoidCallback onOpenInventory;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = context.typography;

    final products = context.read<ProductProvider>();
    final reorder = products.reorderCandidates;
    final nameById = <String, String>{
      for (final p in products.allProducts) p.id: p.name,
    };

    Widget row(IconData icon, String title, String caption,
        {Widget? trailing}) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
        child: Row(
          children: [
            Icon(icon, size: 18, color: colors.textTertiary),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: typography.bodyStrong,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                  Text(caption, style: typography.caption),
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: AppSpacing.sm),
              trailing,
            ],
          ],
        ),
      );
    }

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(AppSpacing.lg),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 560),
        child: AppCard(
          padding: const EdgeInsets.all(AppSpacing.lg),
          clipContent: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Text('Stock alerts', style: typography.h3),
                  const Spacer(),
                  Text('${reorder.length + expiring.length}',
                      style: typography.numberSm.copyWith(
                        color: colors.textTertiary,
                      )),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              Container(height: 1, color: colors.border),
              const SizedBox(height: AppSpacing.sm),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (reorder.isEmpty && expiring.isEmpty) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(
                              vertical: AppSpacing.lg),
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.check_circle_outline,
                                    size: 34, color: colors.success),
                                const SizedBox(height: AppSpacing.sm),
                                Text('All caught up', style: typography.h3),
                                const SizedBox(height: AppSpacing.xxs),
                                Text(
                                  'No low-stock items or batches expiring '
                                  'in the next 30 days.',
                                  style: typography.body,
                                  textAlign: TextAlign.center,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                      if (reorder.isNotEmpty) ...[
                        Row(
                          children: [
                            Text('LOW / OUT OF STOCK',
                                style: typography.overline
                                    .copyWith(color: colors.textTertiary)),
                            const Spacer(),
                            StatusBadge(
                              label: '${reorder.length}',
                              tone: StatusTone.warning,
                              dense: true,
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.xxs),
                        for (final p in reorder.take(30))
                          row(
                            Icons.inventory_2,
                            p.name,
                            '${p.quantity} in stock',
                            trailing: StatusBadge(
                              label: p.quantity <= 0 ? 'Out' : 'Low',
                              tone: p.quantity <= 0
                                  ? StatusTone.danger
                                  : StatusTone.warning,
                              dense: true,
                            ),
                          ),
                        const SizedBox(height: AppSpacing.sm),
                      ],
                      if (expiring.isNotEmpty) ...[
                        const SizedBox(height: AppSpacing.sm),
                        Row(
                          children: [
                            Text('EXPIRING IN 30 DAYS',
                                style: typography.overline
                                    .copyWith(color: colors.textTertiary)),
                            const Spacer(),
                            StatusBadge(
                              label: '${expiring.length}',
                              tone: StatusTone.danger,
                              dense: true,
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.xxs),
                        for (final b in expiring.take(30))
                          row(
                            Icons.event,
                            nameById[b.productId] ?? b.batchNumber,
                            b.expiryDate == null
                                ? 'No expiry date'
                                : 'Batch ${b.batchNumber} · expires '
                                    '${_date(b.expiryDate!)}',
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Container(height: 1, color: colors.border),
              const SizedBox(height: AppSpacing.sm),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Close'),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  if (reorder.isNotEmpty)
                    FilledButton.icon(
                      onPressed: () {
                        Navigator.of(context).pop();
                        onOpenInventory();
                      },
                      icon: const Icon(Icons.inventory_2, size: 18),
                      label: const Text('View stock'),
                      style: FilledButton.styleFrom(
                        backgroundColor: colors.primary,
                        foregroundColor: colors.onPrimary,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _date(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';
}

// ---------------------------------------------------------------------------
// User chip + logout
// ---------------------------------------------------------------------------

class _UserChip extends StatelessWidget {
  const _UserChip({required this.name, required this.isAdmin});

  final String name;
  final bool isAdmin;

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
      child: ConstrainedBox(
        // A long user name must never push the top bar off-screen on a narrow
        // POS window; it ellipsizes instead.
        constraints: const BoxConstraints(maxWidth: 220),
        child: Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
          decoration: BoxDecoration(
            color: colors.surfaceMuted,
            borderRadius: AppRadius.pillRadius,
            border: Border.all(color: colors.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 26,
                height: 26,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                  color: Colors.transparent,
                  shape: BoxShape.circle,
                ),
                child: CircleAvatar(
                  radius: 13,
                  backgroundColor: colors.primarySoft,
                  child: Text(
                    initials,
                    style: typography.caption.copyWith(
                      color: colors.onPrimarySoft,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Flexible(
                child: Text(
                  name,
                  style: typography.bodyStrong,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LogoutButton extends StatefulWidget {
  const _LogoutButton({required this.onLogout});

  final VoidCallback onLogout;

  @override
  State<_LogoutButton> createState() => _LogoutButtonState();
}

class _LogoutButtonState extends State<_LogoutButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = context.typography;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Tooltip(
        message: 'Log out',
        child: InkWell(
          borderRadius: AppRadius.controlRadius,
          onTap: widget.onLogout,
          child: Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _hovered ? colors.dangerSoft : Colors.transparent,
              borderRadius: AppRadius.controlRadius,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.logout,
                  size: 18,
                  color: _hovered ? colors.danger : colors.textTertiary,
                ),
                const SizedBox(width: AppSpacing.xs),
                Text(
                  'Logout',
                  style: typography.bodyStrong.copyWith(
                    color: _hovered ? colors.danger : colors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}