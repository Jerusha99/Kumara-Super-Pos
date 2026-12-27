import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../data/models/category.dart';
import '../../../data/models/product.dart';
import '../../providers/category_provider.dart';
import '../../providers/product_provider.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_money.dart';
import '../../widgets/custom_widgets.dart';

/// Two related stock reports in one place:
///
///   * **Out of Stock** — a detailed finder for everything that cannot be
///     sold right now (and everything running low), with the numbers a
///     purchase decision needs: stock, reorder level, cost, selling price and
///     the value tied up.
///   * **Stock Value** — the total price of the stock on hand: what it cost,
///     what it will sell for, and the profit in between, per product and in
///     total.
///
/// Both read the already-loaded [ProductProvider] catalogue, so the figures are
/// the same ones the POS and Inventory show.
class StockHealthScreen extends StatefulWidget {
  const StockHealthScreen({super.key});

  @override
  State<StockHealthScreen> createState() => _StockHealthScreenState();
}

class _StockHealthScreenState extends State<StockHealthScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs =
      TabController(length: 2, vsync: this)..addListener(_onTabChanged);

  final TextEditingController _outSearch = TextEditingController();
  final TextEditingController _valueSearch = TextEditingController();

  /// 'Out of stock' | 'Low stock' | 'All needing reorder'
  String _outFilter = 'Out of stock';

  /// 'All' or a category id.
  String _valueCategory = 'All';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
  }

  void _onTabChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final products = context.read<ProductProvider>();
    final categories = context.read<CategoryProvider>();
    await products.loadProducts();
    if (categories.categories.isEmpty) {
      await categories.loadCategories();
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    _outSearch.dispose();
    _valueSearch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final products = context.watch<ProductProvider>().allProducts;
    final categories = context.watch<CategoryProvider>().categories;
    final catNames = <String, String>{for (final c in categories) c.id: c.name};
    final colors = context.appColors;

    return Scaffold(
      backgroundColor: colors.canvas,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Column(
              children: [
                DashboardHeroPanel(
                  eyebrow: 'Inventory Insights',
                  title: 'Stock Health & Value',
                  subtitle:
                      'Spot out-of-stock products and inspect total inventory value',
                  icon: Icons.insights_rounded,
                  badge: 'Health',
                  leading: IconButton(
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.white.withValues(alpha: 0.16),
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.arrow_back_rounded),
                  ),
                  actions: [
                    HeroPrimaryButton(
                      icon: Icons.refresh_rounded,
                      label: 'Refresh',
                      onPressed: _refresh,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: colors.border),
                  ),
                  child: TabBar(
                    controller: _tabs,
                    dividerColor: Colors.transparent,
                    indicatorSize: TabBarIndicatorSize.tab,
                    indicator: BoxDecoration(
                      color: colors.primarySoft,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    labelColor: colors.onPrimarySoft,
                    labelStyle: const TextStyle(fontWeight: FontWeight.w700),
                    unselectedLabelColor: colors.textSecondary,
                    tabs: const [
                      Tab(
                        icon: Icon(Icons.remove_shopping_cart_outlined, size: 18),
                        text: 'Out of Stock',
                      ),
                      Tab(
                        icon: Icon(Icons.price_check_outlined, size: 18),
                        text: 'Stock Value',
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                _buildOutOfStockTab(products, catNames),
                _buildStockValueTab(products, catNames),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ───────────────────────── Out of stock tab ─────────────────────────────

  Widget _buildOutOfStockTab(
    List<Product> all,
    Map<String, String> catNames,
  ) {
    final colors = context.appColors;
    int levelOf(Product p) => p.reorderLevel ?? 10;

    final out = all.where((p) => p.quantity <= 0).toList();
    final low = all
        .where((p) => p.quantity > 0 && p.quantity < levelOf(p))
        .toList();

    final List<Product> source;
    switch (_outFilter) {
      case 'Low stock':
        source = low;
      case 'All needing reorder':
        source = [...out, ...low];
      case 'Out of stock':
      default:
        source = out;
    }

    final query = _outSearch.text.trim().toLowerCase();
    final rows = query.isEmpty
        ? source
        : source
            .where((p) =>
                p.name.toLowerCase().contains(query) ||
                p.barcode.toLowerCase().contains(query))
            .toList();

    rows.sort((a, b) => a.quantity.compareTo(b.quantity));

    final lostRetail = out.fold<double>(
        0, (sum, p) => sum + p.sellingPrice * (p.reorderLevel ?? 10));
    double restockCost = 0;
    for (final p in [...out, ...low]) {
      final target = levelOf(p);
      final shortfall = target - p.quantity;
      if (shortfall > 0) restockCost += p.buyingPrice * shortfall;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              SizedBox(
                width: 220,
                child: StatCard(
                  label: 'Out of stock',
                  value: '${out.length}',
                  icon: Icons.error_outline,
                  color: colors.danger,
                  subtext: 'cannot be sold right now',
                ),
              ),
              SizedBox(
                width: 220,
                child: StatCard(
                  label: 'Low stock',
                  value: '${low.length}',
                  icon: Icons.warning_amber_rounded,
                  color: colors.warning,
                  subtext: 'below the reorder level',
                ),
              ),
              SizedBox(
                width: 220,
                child: StatCard(
                  label: 'Est. restock cost',
                  value: AppMoney.compact(restockCost),
                  icon: Icons.local_shipping_outlined,
                  color: colors.accent,
                  subtext: 'to refill out + low to target',
                ),
              ),
              SizedBox(
                width: 220,
                child: StatCard(
                  label: 'Lost sales / cycle',
                  value: AppMoney.compact(lostRetail),
                  icon: Icons.trending_down,
                  color: colors.primaryPressed,
                  subtext: 'out-of-stock items at retail',
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _outSearch,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    hintText: 'Search by name or barcode…',
                    prefixIcon: const Icon(Icons.search),
                    isDense: true,
                    filled: true,
                    fillColor: colors.surface,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    suffixIcon: _outSearch.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear),
                            tooltip: 'Clear search',
                            onPressed: () {
                              _outSearch.clear();
                              setState(() {});
                            },
                          ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final f in const [
                    'Out of stock',
                    'Low stock',
                    'All needing reorder',
                  ])
                    ChoiceChip(
                      label: Text(f),
                      selected: _outFilter == f,
                      onSelected: (_) => setState(() => _outFilter = f),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: rows.isEmpty
              ? const EmptyState(
                  icon: Icons.check_circle_outline,
                  title: 'Nothing here',
                  message:
                      'No products match this view. Try another filter or search.',
                )
              : _stockTable(
                  rows: rows,
                  catNames: catNames,
                  onTap: (p) => _showProductDetail(p, catNames),
                ),
        ),
      ],
    );
  }

  Widget _stockTable({
    required List<Product> rows,
    required Map<String, String> catNames,
    required void Function(Product) onTap,
  }) {
    final colors = context.appColors;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: _headerRow(const [
            ('Product', 4),
            ('Category', 2),
            ('Stock', 1),
            ('Reorder', 1),
            ('Cost', 2),
            ('Selling', 2),
            ('Value (cost)', 2),
          ]),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView.separated(
            itemCount: rows.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final p = rows[i];
              final level = p.reorderLevel ?? 10;
              final isOut = p.quantity <= 0;
              return InkWell(
                onTap: () => onTap(p),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        flex: 4,
                        child: Row(
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              margin: const EdgeInsets.only(right: 8),
                              decoration: BoxDecoration(
                                color: isOut
                                    ? colors.danger
                                    : colors.warning,
                                shape: BoxShape.circle,
                              ),
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    p.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (p.barcode.isNotEmpty)
                                    Text(
                                      p.barcode,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: colors.textSecondary,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          catNames[p.categoryId] ?? '—',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      Expanded(
                        flex: 1,
                        child: Text(
                          p.stockLabel(p.quantity),
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: isOut
                                ? colors.danger
                                : colors.warning,
                          ),
                        ),
                      ),
                      Expanded(flex: 1, child: Text('$level')),
                      Expanded(
                        flex: 2,
                        child: Text(AppMoney.plain(p.buyingPrice)),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(AppMoney.plain(p.sellingPrice)),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          AppMoney.plain(p.buyingPrice * p.quantity),
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  // ───────────────────────── Stock value tab ──────────────────────────────

  Widget _buildStockValueTab(
    List<Product> all,
    Map<String, String> catNames,
  ) {
    final colors = context.appColors;
    final stocked = all.where((p) => p.quantity > 0).toList();

    final query = _valueSearch.text.trim().toLowerCase();
    final rows = stocked.where((p) {
      if (_valueCategory != 'All' && p.categoryId != _valueCategory) {
        return false;
      }
      if (query.isEmpty) return true;
      return p.name.toLowerCase().contains(query) ||
          p.barcode.toLowerCase().contains(query);
    }).toList();

    double cost = 0, retail = 0, units = 0;
    for (final p in rows) {
      cost += p.buyingPrice * p.quantity;
      retail += p.sellingPrice * p.quantity;
      units += p.quantity;
    }
    final profit = retail - cost;

    // Whole-shop totals (ignoring the filters) so the headline never shrinks
    // just because a filter is active.
    double totalCost = 0, totalRetail = 0;
    for (final p in stocked) {
      totalCost += p.buyingPrice * p.quantity;
      totalRetail += p.sellingPrice * p.quantity;
    }

    final categories = context.watch<CategoryProvider>().categories;

    // Guard against a stale filter value (the category could have been deleted
    // since it was chosen) so the dropdown never asserts on a value it cannot
    // find among its items.
    if (_valueCategory != 'All' &&
        !categories.any((c) => c.id == _valueCategory)) {
      _valueCategory = 'All';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              SizedBox(
                width: 230,
                child: StatCard(
                  label: 'Total price of stock',
                  value: AppMoney.compact(totalRetail),
                  icon: Icons.sell_outlined,
                  color: colors.primary,
                  subtext: 'retail value of all stock on hand',
                ),
              ),
              SizedBox(
                width: 230,
                child: StatCard(
                  label: 'Stock cost value',
                  value: AppMoney.compact(totalCost),
                  icon: Icons.account_balance_wallet_outlined,
                  color: colors.accent,
                  subtext: 'what this stock cost you',
                ),
              ),
              SizedBox(
                width: 230,
                child: StatCard(
                  label: 'Potential profit',
                  value: AppMoney.compact(totalRetail - totalCost),
                  icon: Icons.trending_up,
                  color: colors.success,
                  subtext: 'if all stock sells at its price',
                ),
              ),
              SizedBox(
                width: 230,
                child: StatCard(
                  label: 'Products in stock',
                  value: '${stocked.length}',
                  icon: Icons.inventory_2_outlined,
                  color: colors.primaryPressed,
                  subtext: 'with a quantity above zero',
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _valueSearch,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    hintText: 'Search by name or barcode…',
                    prefixIcon: const Icon(Icons.search),
                    isDense: true,
                    filled: true,
                    fillColor: colors.surface,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    suffixIcon: _valueSearch.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear),
                            tooltip: 'Clear search',
                            onPressed: () {
                              _valueSearch.clear();
                              setState(() {});
                            },
                          ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 240,
                child: DropdownButtonFormField<String>(
                  value: _valueCategory,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: 'Category',
                    isDense: true,
                    filled: true,
                    fillColor: colors.surface,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  items: [
                    const DropdownMenuItem(value: 'All', child: Text('All')),
                    for (final Category c in categories)
                      DropdownMenuItem(
                        value: c.id,
                        child: Text(
                          c.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) =>
                      setState(() => _valueCategory = v ?? 'All'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: rows.isEmpty
              ? const EmptyState(
                  icon: Icons.inventory_2_outlined,
                  title: 'No stock to value',
                  message: 'Nothing matches this category or search.',
                )
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: _headerRow(const [
                        ('Product', 4),
                        ('Category', 2),
                        ('Qty', 1),
                        ('Cost', 2),
                        ('Value (cost)', 2),
                        ('Selling', 2),
                        ('Value (retail)', 2),
                      ]),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.separated(
                        itemCount: rows.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (context, i) {
                          final p = rows[i];
                          return Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 10,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  flex: 4,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        p.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      if (p.barcode.isNotEmpty)
                                        Text(
                                          p.barcode,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: colors.textSecondary,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                Expanded(
                                  flex: 2,
                                  child: Text(
                                    catNames[p.categoryId] ?? '—',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                                Expanded(
                                  flex: 1,
                                  child: Text(
                                    p.stockLabel(p.quantity),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  flex: 2,
                                  child: Text(AppMoney.plain(p.buyingPrice)),
                                ),
                                Expanded(
                                  flex: 2,
                                  child: Text(
                                    AppMoney.plain(p.buyingPrice * p.quantity),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  flex: 2,
                                  child: Text(AppMoney.plain(p.sellingPrice)),
                                ),
                                Expanded(
                                  flex: 2,
                                  child: Text(
                                    AppMoney.plain(
                                        p.sellingPrice * p.quantity),
                                    style: TextStyle(
                                      fontWeight: FontWeight.w600,
                                      color: colors.success,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: colors.primarySoft,
                        border: Border(
                          top: BorderSide(color: colors.border),
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            flex: 7,
                            child: Text(
                              'Showing ${rows.length} product(s) · '
                              '${AppMoney.compactPlain(units)} unit(s)',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          Expanded(
                            flex: 2,
                            child: Text(
                              AppMoney.plain(cost),
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          const Expanded(flex: 4, child: SizedBox()),
                          Expanded(
                            flex: 2,
                            child: Text(
                              AppMoney.plain(retail),
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: colors.success,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      color: colors.canvas,
                      child: Text(
                        'Filtered totals: cost ${AppMoney.format(cost)} · '
                        'retail ${AppMoney.format(retail)} · '
                        'profit ${AppMoney.format(profit)}',
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  // ───────────────────────── Shared helpers ───────────────────────────────

  Widget _headerRow(List<(String, int)> cells) {
    final colors = context.appColors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          for (final (label, flex) in cells)
            Expanded(
              flex: flex,
              child: Text(
                label,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12,
                  color: colors.textSecondary,
                ),
              ),
            ),
        ],
      ),
    );
  }

  void _showProductDetail(Product p, Map<String, String> catNames) {
    final level = p.reorderLevel ?? 10;
    final margin =
        p.sellingPrice > 0 ? (p.sellingPrice - p.buyingPrice) / p.sellingPrice : 0.0;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(p.name),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _detailLine('Status',
                  p.quantity <= 0 ? 'Out of stock' : 'Low stock'),
              _detailLine('Barcode', p.barcode.isEmpty ? '—' : p.barcode),
              _detailLine('Category', catNames[p.categoryId] ?? '—'),
              _detailLine('Stock on hand', p.stockLabel(p.quantity)),
              _detailLine('Reorder level', '$level'),
              _detailLine(
                  'Suggested reorder', '${(level - p.quantity).ceil().clamp(0, 1 << 30)}'),
              _detailLine('Buying price', AppMoney.format(p.buyingPrice)),
              _detailLine('Selling price', AppMoney.format(p.sellingPrice)),
              _detailLine('Profit / unit',
                  AppMoney.format(p.sellingPrice - p.buyingPrice)),
              _detailLine('Margin', AppMoney.percent(margin)),
              _detailLine('Stock value (cost)',
                  AppMoney.format(p.buyingPrice * p.quantity)),
              _detailLine('Stock value (retail)',
                  AppMoney.format(p.sellingPrice * p.quantity)),
            ],
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () {
              final text = '${p.name} (${p.barcode}) — stock '
                  '${p.stockLabel(p.quantity)}, reorder level $level, cost '
                  '${AppMoney.format(p.buyingPrice)}, selling '
                  '${AppMoney.format(p.sellingPrice)}';
              Clipboard.setData(ClipboardData(text: text));
              Navigator.of(context).pop();
              ScaffoldMessenger.of(this.context).showSnackBar(
                const SnackBar(content: Text('Details copied')),
              );
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('Copy'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _detailLine(String label, String value) {
    final colors = context.appColors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 150,
            child: Text(
              label,
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}
