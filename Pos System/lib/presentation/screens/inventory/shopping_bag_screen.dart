import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/constants/responsive.dart';
import '../../../data/database/database_service.dart';
import '../../../data/models/cart_item.dart';
import '../../../data/models/product.dart';
import '../../../data/models/sale.dart';
import '../../../data/models/shopping_bag.dart';
import '../../../data/services/supabase_sync_service.dart';
import '../../providers/auth_provider.dart';
import '../../providers/settings_provider.dart';
import '../../theme/app_colors.dart';
import '../../widgets/custom_widgets.dart';
import '../../widgets/date_range_filter_bar.dart';

/// Dedicated "Shopping Bags" section.
///
/// The shop buys bulk shopping bags at several prices and stocks the bundles.
/// From here the owner records what happened to each bundle — taken for the
/// shop's own use or sold to a customer — and sees the today's profit/loss.
///
/// A bundle sold from here is a REAL bill: it is written to sales (so it shows
/// in revenue, bill history and the cash drawer), the bundle stock comes down
/// and the sold count is logged, all in one transaction. Bags are tracked in
/// their own `shopping_bags` table, completely separate from grocery stock.
class ShoppingBagScreen extends StatefulWidget {
  const ShoppingBagScreen({super.key});

  @override
  State<ShoppingBagScreen> createState() => _ShoppingBagScreenState();
}

class _ShoppingBagScreenState extends State<ShoppingBagScreen> {
  final DatabaseService _db = DatabaseService();
  List<ShoppingBag> _bags = [];
  Map<String, dynamic> _summary = const {};

  /// Shop-use rows in the selected period, newest first — the raw material for
  /// the "count bags used in the shop" view.
  List<ShoppingBagUsage> _shopUse = const [];

  /// Every movement in the selected period (sells, shop use, restocks), used to
  /// break the period down **per bag type** on each card.
  List<ShoppingBagUsage> _movements = const [];
  bool _loading = true;

  DateRangePreset _preset = DateRangePreset.today;
  DateTimeRange? _customRange;

  DateWindow get _window =>
      DateRangeFilterBar.windowFor(_preset, custom: _customRange);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final window = _window;
    final bags = await _db.getShoppingBags();
    final summary = await _db.getShoppingBagSummary(
        window.effectiveStart, window.effectiveEnd);
    final shopUse = await _db.getShoppingBagShopUseDetail(
        window.effectiveStart, window.effectiveEnd);
    final movements = await _db.getShoppingBagUsageBetween(
        window.effectiveStart, window.effectiveEnd);
    if (!mounted) return;
    setState(() {
      _bags = bags;
      _summary = summary;
      _shopUse = shopUse;
      _movements = movements;
      _loading = false;
    });
  }

  double _s(String key) => ((_summary[key] as num?)?.toDouble()) ?? 0;

  /// Per-bag-type totals for the selected period, computed from the movements
  /// so each card can show its own sold / used / restock figures and profit
  /// without opening anything.
  ({
    double soldQty,
    double soldValue,
    double soldProfit,
    double usedQty,
    double usedCost,
    double restockQty
  }) _perBag(String bagId) {
    var soldQty = 0.0, soldValue = 0.0, soldCost = 0.0;
    var usedQty = 0.0, usedCost = 0.0, restockQty = 0.0;
    for (final u in _movements) {
      if (u.bagId != bagId) continue;
      switch (u.type) {
        case 'customer_sell':
          soldQty += u.quantity;
          soldValue += u.value;
          soldCost += u.cost;
        case 'shop_use':
          usedQty += u.quantity;
          usedCost += u.cost;
        case 'restock':
          restockQty += u.quantity;
      }
    }
    return (
      soldQty: soldQty,
      soldValue: soldValue,
      soldProfit: soldValue - soldCost,
      usedQty: usedQty,
      usedCost: usedCost,
      restockQty: restockQty,
    );
  }

  @override
  Widget build(BuildContext context) {
    final responsive = context.responsive;
    final colors = context.appColors;
    final symbol = context.watch<SettingsProvider>().settings.currencySymbol;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Shopping Bags'),
        elevation: 2,
        actions: [
          IconButton(
            tooltip: 'Count bags used in the shop',
            icon: const Icon(Icons.calculate_outlined),
            onPressed: _showShopUseCount,
          ),
          IconButton(
            tooltip: 'Recent activity',
            icon: const Icon(Icons.history),
            onPressed: _showHistory,
          ),
        ],
        flexibleSpace: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [colors.primary, colors.primaryPressed],
            ),
          ),
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Padding(
              padding: EdgeInsets.all(responsive.paddingMedium),
              // The whole page is ONE scroll view. The header (hero panel,
              // date filter, summary chips, shop-use card) is taller than a
              // small window, and when it sat in a Column above the bag list
              // it squeezed the list to nothing — the operator could not
              // scroll at all and the bags were invisible. Now the header
              // scrolls away and the bags stay reachable at any window size.
              child: CustomScrollView(
                slivers: [
                  SliverToBoxAdapter(
                    child: DashboardHeroPanel(
                      title: 'Shopping Bags',
                      subtitle:
                          'Buy bulk bags, stock the bundles, then record bundles '
                          'used in the shop and bundles sold to customers. Give a '
                          'bundle a barcode and it can be scanned at the till.',
                      icon: Icons.shopping_bag,
                      colors: const [Color(0xFF11998E), Color(0xFF38EF7D)],
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: SizedBox(height: responsive.paddingMedium),
                  ),
                  SliverToBoxAdapter(
                    child: DateRangeFilterBar(
                      selectedPreset: _preset,
                      customRange: _customRange,
                      onSelected: (preset, custom) {
                        setState(() {
                          _preset = preset;
                          _customRange = custom;
                        });
                        _load();
                      },
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: SizedBox(height: responsive.paddingMedium),
                  ),
                  SliverToBoxAdapter(
                    child: _summaryRow(symbol, responsive, _window.label),
                  ),
                  SliverToBoxAdapter(
                    child: SizedBox(height: responsive.paddingSmall),
                  ),
                  SliverToBoxAdapter(
                    child: _shopUseBar(symbol, responsive, _window.label),
                  ),
                  SliverToBoxAdapter(
                    child: SizedBox(height: responsive.paddingMedium),
                  ),
                  SliverToBoxAdapter(
                    child: Row(
                      children: [
                        Text(
                          'Bulk bag types',
                          style: TextStyle(
                            fontSize: responsive.heading2,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const Spacer(),
                        ElevatedButton.icon(
                          onPressed: () => _showBagDialog(),
                          icon: const Icon(Icons.add),
                          label: const Text('Add Bag to Stock'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: colors.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: SizedBox(height: responsive.paddingMedium),
                  ),
                  if (_bags.isEmpty)
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: _emptyState(responsive),
                    )
                  else
                    SliverList.separated(
                      itemCount: _bags.length,
                      separatorBuilder: (_, __) =>
                          SizedBox(height: responsive.paddingSmall),
                      itemBuilder: (context, index) =>
                          _bagTile(_bags[index], symbol, responsive),
                    ),
                ],
              ),
            ),
    );
  }

  Widget _emptyState(ResponsiveSize responsive) {
    final colors = context.appColors;
    // Scrollable so the message never overflows a short window.
    return SingleChildScrollView(
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.shopping_bag_outlined,
                size: responsive.iconLarge, color: colors.textSecondary),
            SizedBox(height: responsive.paddingMedium),
            Text(
              'No bulk bags yet',
              style: TextStyle(
                fontSize: responsive.heading3,
                color: colors.textSecondary,
              ),
            ),
            SizedBox(height: responsive.paddingSmall),
            Text(
              'Add a bulk bag you buy (e.g. "Big bag bundle") with its bundle '
              'buying price, selling price and opening stock, then give it a '
              'barcode so it can be scanned at the till.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: responsive.bodySmall,
                color: colors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _summaryRow(
      String symbol, ResponsiveSize responsive, String periodLabel) {
    final colors = context.appColors;
    final stock = _bags.fold<double>(0, (s, b) => s + b.quantity);
    final stockValue =
        _bags.fold<double>(0, (s, b) => s + b.buyingPrice * b.quantity);
    final soldProfit = _s('soldValue') - _s('soldCost');
    return Wrap(
      spacing: responsive.paddingMedium,
      runSpacing: responsive.paddingSmall,
      children: [
        _summaryChip(
          '${_bags.length}',
          'Bag types',
          Icons.category,
          colors.accent,
          responsive,
        ),
        _summaryChip(
          fmtQty(stock),
          'Bundles in stock',
          Icons.inventory_2,
          colors.primary,
          responsive,
        ),
        _summaryChip(
          '$symbol ${stockValue.toStringAsFixed(2)}',
          'Stock value (cost)',
          Icons.payments_outlined,
          colors.warning,
          responsive,
        ),
        _summaryChip(
          '${fmtQty(_s('soldQty'))} · $symbol '
              '${_s('soldValue').toStringAsFixed(2)}',
          'Sold to customers ($periodLabel)',
          Icons.sell_outlined,
          colors.success,
          responsive,
        ),
        _summaryChip(
          '$symbol ${soldProfit.toStringAsFixed(2)}',
          'Profit on bag sales ($periodLabel)',
          Icons.trending_up,
          colors.success,
          responsive,
        ),
        _summaryChip(
          '${fmtQty(_s('usedQty'))} · $symbol '
              '${_s('usedCost').toStringAsFixed(2)}',
          'Used in shop ($periodLabel)',
          Icons.storefront_outlined,
          colors.danger,
          responsive,
        ),
      ],
    );
  }

  Widget _summaryChip(String value, String label, IconData icon, Color color,
      ResponsiveSize responsive) {
    final colors = context.appColors;
    return GroceryCard(
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: responsive.paddingMedium,
          vertical: responsive.paddingSmall,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: responsive.iconSmall),
            const SizedBox(width: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(value,
                    style: TextStyle(
                      fontSize: responsive.bodyLarge,
                      fontWeight: FontWeight.bold,
                      color: color,
                    )),
                Text(label,
                    style: TextStyle(
                      fontSize: responsive.bodyTiny,
                      color: colors.textSecondary,
                    )),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// The shop-use counter the client asked for: how many bundles the shop itself
  /// took in the period, broken down per bag type, with a button to open the
  /// full counted list. This is the "count the bags used for the shop" view.
  Widget _shopUseBar(
      String symbol, ResponsiveSize responsive, String periodLabel) {
    final colors = context.appColors;
    final total = _s('usedQty');
    final cost = _s('usedCost');
    // Per-type breakdown shown as chips so the answer is on screen without a
    // tap: "Big bag bundle 6 · Mini 3".
    final byBag = <String, double>{};
    for (final u in _shopUse) {
      byBag[u.bagLabel] = (byBag[u.bagLabel] ?? 0) + u.quantity;
    }
    return GroceryCard(
      child: Padding(
        padding: EdgeInsets.all(responsive.paddingMedium),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: colors.warning.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(responsive.radiusSmall),
              ),
              child: Icon(Icons.storefront_outlined, color: colors.warning),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Bags used in the shop · $periodLabel',
                    style: TextStyle(
                      fontSize: responsive.bodyLarge,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${fmtQty(total)} bundle${total == 1 ? '' : 's'} taken for '
                    'shop use  ·  cost $symbol ${cost.toStringAsFixed(2)}',
                    style: TextStyle(
                      fontSize: responsive.bodySmall,
                      color: colors.textSecondary,
                    ),
                  ),
                  if (byBag.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final entry in byBag.entries)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: colors.warning.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              '${entry.key}: ${fmtQty(entry.value)}',
                              style: TextStyle(
                                fontSize: responsive.bodyTiny,
                                fontWeight: FontWeight.w600,
                                color: colors.warning,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              onPressed: _showShopUseCount,
              icon: const Icon(Icons.calculate_outlined, size: 18),
              label: const Text('Count'),
            ),
          ],
        ),
      ),
    );
  }

  /// Full counted breakdown of shop-use bundles for the selected period, per
  /// bag type and per movement, with the day/date each was taken.
  Future<void> _showShopUseCount() async {
    final symbol = context.read<SettingsProvider>().settings.currencySymbol;
    final colors = context.appColors;
    final window = _window;
    final rows = _shopUse;

    // Bundle count and cost per bag type.
    final byBag = <String, List<ShoppingBagUsage>>{};
    for (final u in rows) {
      byBag.putIfAbsent(u.bagLabel, () => []).add(u);
    }
    final grandQty = rows.fold<double>(0, (s, u) => s + u.quantity);
    final grandCost = rows.fold<double>(0, (s, u) => s + u.cost);

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Bags used in the shop · ${window.label}'),
        content: SizedBox(
          width: 520,
          height: 460,
          child: rows.isEmpty
              ? Center(
                  child: Text(
                    'No bags taken for shop use in this period.\n\n'
                    'Use the orange button on a bag to record bundles taken '
                    'for the shop.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: colors.textSecondary),
                  ),
                )
              : ListView(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: colors.warning.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.storefront_outlined,
                              color: colors.warning),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              '${fmtQty(grandQty)} bundle'
                              '${grandQty == 1 ? '' : 's'} used in the shop',
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 15),
                            ),
                          ),
                          Text(
                            '$symbol ${grandCost.toStringAsFixed(2)}',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: colors.warning,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    for (final entry in byBag.entries) ...[
                      Padding(
                        padding: const EdgeInsets.only(top: 8, bottom: 4),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                entry.key,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold),
                              ),
                            ),
                            Text(
                              '${fmtQty(entry.value.fold<double>(0, (s, u) => s + u.quantity))} '
                              'bundle${entry.value.length == 1 ? '' : 's'}',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: colors.warning,
                              ),
                            ),
                          ],
                        ),
                      ),
                      for (final u in entry.value)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.remove_circle_outline,
                              color: colors.warning, size: 20),
                          title: Text(
                            '${fmtQty(u.quantity)} bundle'
                            '${u.quantity == 1 ? '' : 's'} taken',
                          ),
                          subtitle: Text(
                            u.createdAt.toLocal().toString().substring(0, 16),
                          ),
                          trailing: Text(
                            '$symbol ${u.cost.toStringAsFixed(2)}',
                            style: TextStyle(color: colors.textSecondary),
                          ),
                        ),
                    ],
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _bagTile(ShoppingBag bag, String symbol, ResponsiveSize responsive) {
    final colors = context.appColors;
    final out = bag.quantity <= 0;
    final p = _perBag(bag.id);
    final windowLabel = _window.label;

    return GroceryCard(
      child: Padding(
        padding: EdgeInsets.all(responsive.paddingMedium),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── Header: name, barcode, in-stock badge ────────────────────
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(
                    color: colors.primarySoft,
                    borderRadius: BorderRadius.circular(responsive.radiusSmall),
                  ),
                  child: Icon(Icons.shopping_bag, color: colors.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        bag.label,
                        style: TextStyle(
                          fontSize: responsive.bodyLarge,
                          fontWeight: FontWeight.bold,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Icon(Icons.qr_code_2,
                              size: 14, color: colors.textSecondary),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              bag.barcode.isEmpty
                                  ? 'No barcode — add one to scan it at the till'
                                  : 'Barcode: ${bag.barcode}',
                              style: TextStyle(
                                fontSize: responsive.bodyTiny,
                                color: bag.barcode.isEmpty
                                    ? colors.textSecondary
                                    : colors.accent,
                                fontWeight: bag.barcode.isEmpty
                                    ? FontWeight.normal
                                    : FontWeight.w600,
                                fontStyle: bag.barcode.isEmpty
                                    ? FontStyle.italic
                                    : FontStyle.normal,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: (out ? colors.danger : colors.primary)
                        .withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    out ? 'OUT OF STOCK' : '${fmtQty(bag.quantity)} in stock',
                    style: TextStyle(
                      fontSize: responsive.bodyTiny,
                      fontWeight: FontWeight.bold,
                      color: out ? colors.danger : colors.primary,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // ── Prices ───────────────────────────────────────────────────
            Row(
              children: [
                Expanded(
                  child: _metric(
                    'Buy / bundle',
                    '$symbol ${bag.buyingPrice.toStringAsFixed(2)}',
                    Icons.shopping_cart_checkout,
                    colors.textSecondary,
                    responsive,
                  ),
                ),
                Expanded(
                  child: _metric(
                    'Sell / bundle',
                    '$symbol ${bag.price.toStringAsFixed(2)}',
                    Icons.sell_outlined,
                    colors.accent,
                    responsive,
                  ),
                ),
                Expanded(
                  child: _metric(
                    'Profit / bundle',
                    '$symbol ${bag.profitPerBundle.toStringAsFixed(2)}',
                    Icons.trending_up,
                    colors.success,
                    responsive,
                  ),
                ),
              ],
            ),
            const Divider(height: 22),

            // ── This period, per bag type ────────────────────────────────
            Text(
              'This period · $windowLabel',
              style: TextStyle(
                fontSize: responsive.bodyTiny,
                fontWeight: FontWeight.bold,
                color: colors.textSecondary,
                letterSpacing: 0.4,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _metric(
                    'Sold to customers',
                    '${fmtQty(p.soldQty)} · $symbol '
                        '${p.soldValue.toStringAsFixed(2)}',
                    Icons.point_of_sale,
                    colors.success,
                    responsive,
                  ),
                ),
                Expanded(
                  child: _metric(
                    'Used in shop',
                    '${fmtQty(p.usedQty)} · $symbol '
                        '${p.usedCost.toStringAsFixed(2)}',
                    Icons.storefront_outlined,
                    colors.warning,
                    responsive,
                  ),
                ),
                Expanded(
                  child: _metric(
                    'Restocked',
                    fmtQty(p.restockQty),
                    Icons.add_circle_outline,
                    colors.accent,
                    responsive,
                  ),
                ),
              ],
            ),
            if (p.soldQty > 0) ...[
              const SizedBox(height: 6),
              Text(
                'Profit on this bag this period: '
                '$symbol ${p.soldProfit.toStringAsFixed(2)}',
                style: TextStyle(
                  fontSize: responsive.bodySmall,
                  fontWeight: FontWeight.bold,
                  color: colors.success,
                ),
              ),
            ],
            const Divider(height: 22),

            // ── Actions: sell / take for shop / restock / edit / delete ──
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              children: [
                OutlinedButton.icon(
                  onPressed: () => _showQtyDialog(
                    bag,
                    title: 'Restock — ${bag.label}',
                    hint: 'Bundles you bought and added to stock',
                    confirmLabel: 'Add to stock',
                    icon: Icons.add_circle_outline,
                    onConfirm: (qty) async {
                      final ok = await _db.recordShoppingBagMovement(
                        bagId: bag.id,
                        quantity: qty,
                        type: 'restock',
                      );
                      if (ok) SupabaseSyncService.instance.notifyDataChanged();
                      return ok;
                    },
                  ),
                  icon: const Icon(Icons.add_circle_outline, size: 18),
                  label: const Text('Restock'),
                ),
                FilledButton.icon(
                  onPressed: out
                      ? null
                      : () => _showQtyDialog(
                            bag,
                            title: 'Sell to customer — ${bag.label}',
                            hint: 'Bundles sold ($symbol '
                                '${bag.price.toStringAsFixed(2)} each) — a '
                                'bill is printed and the money is counted in '
                                'the drawer',
                            confirmLabel: 'Make the bill',
                            icon: Icons.sell_outlined,
                            onConfirm: (qty) =>
                                _sellBundlesToCustomer(bag, qty),
                          ),
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.success,
                  ),
                  icon: const Icon(Icons.sell_outlined, size: 18),
                  label: const Text('Sell to customer'),
                ),
                OutlinedButton.icon(
                  onPressed: out
                      ? null
                      : () => _showQtyDialog(
                            bag,
                            title: 'Use in shop — ${bag.label}',
                            hint: 'Bundles taken from stock for the shop',
                            confirmLabel: 'Take from stock',
                            icon: Icons.remove_circle_outline,
                            onConfirm: (qty) async {
                              final ok = await _db.recordShoppingBagMovement(
                                bagId: bag.id,
                                quantity: -qty,
                                type: 'shop_use',
                              );
                              if (ok) {
                                SupabaseSyncService.instance
                                    .notifyDataChanged();
                              }
                              return ok;
                            },
                          ),
                  icon: const Icon(Icons.storefront_outlined, size: 18),
                  label: const Text('Use in shop'),
                ),
                IconButton(
                  tooltip: 'Edit bag',
                  icon: Icon(Icons.edit, color: colors.accent),
                  onPressed: () => _showBagDialog(bag),
                ),
                IconButton(
                  tooltip: 'Delete bag',
                  icon: Icon(Icons.delete, color: colors.danger),
                  onPressed: () => _confirmDelete(bag),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// One labelled figure inside a bag card (icon, caption, value).
  Widget _metric(
    String label,
    String value,
    IconData icon,
    Color color,
    ResponsiveSize responsive,
  ) {
    final colors = context.appColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: responsive.bodyTiny,
                  color: colors.textSecondary,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: TextStyle(
            fontSize: responsive.bodySmall,
            fontWeight: FontWeight.bold,
            color: color,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }

  // ── Add / edit bag ────────────────────────────────────────────────────────

  /// Add or edit a bulk bag.
  ///
  /// Adding follows the same shape as adding a grocery item to stock: a name,
  /// what one bundle costs and sells for, how many bundles you are stocking,
  /// and the **barcode** the shop types on the bundle so it can be scanned at
  /// the POS counter. The barcode is optional but recommended; duplicate codes
  /// are refused so a scan can never be ambiguous.
  void _showBagDialog([ShoppingBag? existing]) {
    final colors = context.appColors;
    final isEdit = existing != null;
    final labelCtrl = TextEditingController(text: existing?.label ?? '');
    final priceCtrl = TextEditingController(
        text: existing != null ? existing.price.toString() : '');
    final costCtrl = TextEditingController(
        text: existing != null ? existing.buyingPrice.toString() : '');
    final barcodeCtrl = TextEditingController(text: existing?.barcode ?? '');
    final qtyCtrl = TextEditingController(text: '1');

    showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: Text(isEdit ? 'Edit Bulk Bag' : 'Add Bulk Bag to Stock'),
          contentPadding: const EdgeInsets.all(20),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  GroceryTextField(
                    label: 'Bag name * (e.g. Big bag bundle 100 pcs)',
                    controller: labelCtrl,
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: GroceryTextField(
                          label: 'Buying price / bundle *',
                          controller: costCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          onChanged: (_) => setDialogState(() {}),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: GroceryTextField(
                          label: 'Selling price / bundle *',
                          controller: priceCtrl,
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          onChanged: (_) => setDialogState(() {}),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Builder(builder: (_) {
                    final cost = double.tryParse(costCtrl.text.trim());
                    final price = double.tryParse(priceCtrl.text.trim());
                    if (cost == null || price == null) {
                      return const SizedBox.shrink();
                    }
                    final profit = price - cost;
                    return Text(
                      'Profit per bundle: Rs ${profit.toStringAsFixed(2)}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: profit >= 0 ? colors.success : colors.danger,
                      ),
                    );
                  }),
                  const SizedBox(height: 12),
                  GroceryTextField(
                    label:
                        'Barcode (type it on the bundle to scan at the till)',
                    controller: barcodeCtrl,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Optional but recommended. Enter it by hand, exactly like a '
                    'grocery item. Then scanning the bundle at the POS adds it to '
                    'the customer\'s bill and takes the bundle from stock.',
                    style: TextStyle(fontSize: 11, color: colors.textSecondary),
                  ),
                  if (!isEdit) ...[
                    const SizedBox(height: 12),
                    GroceryTextField(
                      label: 'Bundles in stock now (opening stock)',
                      controller: qtyCtrl,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'How many bundles you are adding to stock right now. Leave '
                      '1 for a single bundle; use Restock later for more.',
                      style:
                          TextStyle(fontSize: 11, color: colors.textSecondary),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Text(
                    'Prices and stock are for one whole bundle, not single bags.',
                    style: TextStyle(fontSize: 11, color: colors.textSecondary),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () async {
                final label = labelCtrl.text.trim();
                final price = double.tryParse(priceCtrl.text.trim());
                final cost = double.tryParse(costCtrl.text.trim());
                final barcode = barcodeCtrl.text.trim();
                final openQty =
                    isEdit ? 0.0 : (double.tryParse(qtyCtrl.text.trim()) ?? 1);
                if (label.isEmpty ||
                    price == null ||
                    cost == null ||
                    price < 0 ||
                    cost < 0) {
                  showTopSnackBar(
                    context,
                    SnackBar(
                      content: Text('Enter a name and valid prices'),
                      backgroundColor: colors.danger,
                    ),
                  );
                  return;
                }
                if (!isEdit && openQty < 0) {
                  showTopSnackBar(
                    context,
                    SnackBar(
                      content: Text('Opening stock cannot be negative'),
                      backgroundColor: colors.danger,
                    ),
                  );
                  return;
                }
                // One code, one bundle: a duplicate would make a scan ambiguous.
                if (barcode.isNotEmpty &&
                    await _db.shoppingBagBarcodeTaken(barcode,
                        excludeId: existing?.id)) {
                  if (!context.mounted) return;
                  showTopSnackBar(
                    context,
                    SnackBar(
                      content: Text(
                          'Barcode "$barcode" is already used by another bag'),
                      backgroundColor: colors.danger,
                    ),
                  );
                  return;
                }
                if (isEdit) {
                  final bag = ShoppingBag(
                    id: existing.id,
                    label: label,
                    price: price,
                    buyingPrice: cost,
                    quantity: existing.quantity,
                    barcode: barcode,
                  );
                  await _db.upsertShoppingBag(bag);
                } else {
                  final bag = ShoppingBag(
                    label: label,
                    price: price,
                    buyingPrice: cost,
                    barcode: barcode,
                  );
                  await _db.upsertShoppingBag(bag);
                  if (openQty > 0) {
                    await _db.recordShoppingBagMovement(
                      bagId: bag.id,
                      quantity: openQty,
                      type: 'restock',
                    );
                  }
                }
                SupabaseSyncService.instance.notifyDataChanged();
                if (!context.mounted) return;
                Navigator.pop(dialogContext);
                await _load();
                showTopSnackBar(
                  context,
                  SnackBar(
                    content:
                        Text(isEdit ? 'Bag updated' : 'Bag added to stock'),
                    backgroundColor: colors.success,
                  ),
                );
              },
              child: Text(isEdit ? 'Update' : 'Add to stock'),
            ),
          ],
        ),
      ),
    );
  }

  /// Sells whole bundles to a customer — a REAL bill, not just a stock note.
  ///
  /// The sale is written to `sales` (so it lands in revenue, bill history and
  /// the cash drawer like any other counter sale), the bundle stock comes down
  /// and a `customer_sell` row is logged for the sold/profit counts — all in
  /// the single transaction inside [DatabaseService.completeSale]. Returns
  /// false when there is not enough stock for the requested bundles.
  Future<bool> _sellBundlesToCustomer(ShoppingBag bag, double qty) async {
    if (qty <= 0 || qty > bag.quantity) return false;

    final user = context.read<AuthProvider>().currentUser;
    final total = (bag.price * qty * 100).roundToDouble() / 100;

    // Stub product so the bill line behaves exactly like any other line on the
    // receipt, reports and the LAN mirror. No grocery stock is touched.
    final stub = Product(
      name: bag.label,
      barcode: 'BAG-${bag.id}',
      categoryId: '',
      buyingPrice: bag.buyingPrice,
      sellingPrice: bag.price,
      quantity: 0,
    );

    final sale = Sale(
      cashierId: user?.id ?? '',
      cashierName:
          (user?.fullName ?? '').trim().isEmpty ? 'Shop' : user!.fullName,
      items: [
        SaleItem(
          productId: 'bag:${bag.id}',
          productName: bag.label,
          price: bag.price,
          quantity: qty,
          costPrice: bag.buyingPrice,
        ),
      ],
      subtotal: total,
      totalDiscount: 0,
      totalAmount: total,
      amountReceived: total,
      balance: 0,
      paymentMethod: 'Cash',
      cashAmount: total,
      cardAmount: 0,
    );

    await _db.completeSale(sale, [
      CartItem(
        id: 'bag-charge:${bag.id}',
        product: stub,
        quantity: qty,
        unitPrice: bag.price,
        isBag: true,
        bagId: bag.id,
        bagPrice: bag.price,
        bagCost: bag.buyingPrice,
      ),
    ]);
    SupabaseSyncService.instance.notifyDataChanged();
    return true;
  }

  // ── Restock / sell / shop use ─────────────────────────────────────────────

  void _showQtyDialog(
    ShoppingBag bag, {
    required String title,
    required String hint,
    required String confirmLabel,
    required Future<bool> Function(double qty) onConfirm,
    IconData icon = Icons.check,
  }) {
    final colors = context.appColors;
    final qtyCtrl = TextEditingController(text: '1');
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: qtyCtrl,
              autofocus: true,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: 'Quantity (bundles)',
                helperText: hint,
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'In stock: ${fmtQty(bag.quantity)} bundles  ·  '
              'buy Rs ${bag.buyingPrice.toStringAsFixed(2)}/bundle · '
              'sell Rs ${bag.price.toStringAsFixed(2)}/bundle',
              style: TextStyle(fontSize: 11, color: colors.textSecondary),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          ElevatedButton.icon(
            onPressed: () async {
              final qty = double.tryParse(qtyCtrl.text.trim());
              if (qty == null || qty <= 0) {
                showTopSnackBar(
                  context,
                  SnackBar(
                    content: Text('Enter a valid quantity'),
                    backgroundColor: colors.danger,
                  ),
                );
                return;
              }
              final ok = await onConfirm(qty);
              if (!context.mounted) return;
              Navigator.pop(dialogContext);
              await _load();
              if (!ok) {
                showTopSnackBar(
                  context,
                  SnackBar(
                    content: Text('Not enough bundles in stock'),
                    backgroundColor: colors.danger,
                  ),
                );
                return;
              }
              showTopSnackBar(
                context,
                SnackBar(
                  content: Text('${fmtQty(qty)} × ${bag.label} done'),
                  backgroundColor: colors.success,
                ),
              );
            },
            icon: Icon(icon, size: 18),
            label: Text(confirmLabel),
          ),
        ],
      ),
    );
  }

  Future<void> _showHistory() async {
    final rows = await _db.getShoppingBagUsageHistory(limit: 500);
    final window = _window;
    final visible = window.isAll
        ? rows
        : rows.where((u) => window.includes(u.createdAt)).toList();
    if (!mounted) return;
    final symbol = context.read<SettingsProvider>().settings.currencySymbol;
    final colors = context.appColors;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Bag activity · ${window.label}'),
        content: SizedBox(
          width: 480,
          height: 420,
          child: visible.isEmpty
              ? const Center(child: Text('No bag movements in this period'))
              : ListView.separated(
                  itemCount: visible.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final u = visible[index];
                    final isSell = u.type == 'customer_sell';
                    final isRestock = u.type == 'restock';
                    final label = isSell
                        ? 'Sold to customer'
                        : isRestock
                            ? 'Restocked'
                            : 'Used in shop';
                    final color = isSell
                        ? colors.success
                        : isRestock
                            ? colors.accent
                            : colors.warning;
                    final money = isSell ? u.value : (isRestock ? 0.0 : u.cost);
                    return ListTile(
                      dense: true,
                      leading: Icon(
                        isSell
                            ? Icons.sell_outlined
                            : isRestock
                                ? Icons.add_circle_outline
                                : Icons.storefront_outlined,
                        color: color,
                      ),
                      title: Text('${u.bagLabel} — $label'),
                      subtitle: Text(
                        '${fmtQty(u.quantity)} bundles · '
                        '${u.createdAt.toLocal().toString().substring(0, 16)}',
                      ),
                      trailing: money > 0
                          ? Text('$symbol ${money.toStringAsFixed(2)}',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: color,
                              ))
                          : null,
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDelete(ShoppingBag bag) async {
    final colors = context.appColors;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete Bag'),
        content: Text('Delete "${bag.label}"? Sold/used history stays in the '
            'daily reports.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: colors.danger,
            ),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed ?? false) {
      await _db.deleteShoppingBag(bag.id);
      SupabaseSyncService.instance.notifyDataChanged();
      if (!mounted) return;
      await _load();
      showTopSnackBar(
        context,
        SnackBar(
          content: Text('Bag deleted'),
          backgroundColor: colors.success,
        ),
      );
    }
  }
}
