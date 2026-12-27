import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../../data/database/database_service.dart';
import '../../../data/models/expense.dart';
import '../../../data/models/sale.dart';
import '../../providers/expense_provider.dart';
import '../../providers/reports_provider.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_money.dart';
import '../../theme/app_tokens.dart';
import '../../theme/app_typography.dart';
import '../../widgets/custom_widgets.dart';

/// Pick any date and see everything that happened on it: takings, the till,
/// money paid out and every bill rung up that day.
///
/// This is the "how did we do on that day?" screen. Unlike the dashboard — which
/// reports a *period* — everything here is scoped to exactly one calendar day,
/// and the day is resolved once into an inclusive `start..23:59:59.999` range so
/// nothing at the tail of the day is lost.
///
/// Every figure comes from the same database calls the printed reports use, so
/// the numbers on this screen and the numbers on paper can never disagree.
class DaySalesScreen extends StatefulWidget {
  const DaySalesScreen({super.key, this.embedded = false});

  /// True when hosted inside the Reports tabs; the outer frame is then dropped.
  final bool embedded;

  @override
  State<DaySalesScreen> createState() => _DaySalesScreenState();
}

class _DaySalesScreenState extends State<DaySalesScreen> {
  late DateTime _date;

  bool _loading = true;
  List<Sale> _sales = const [];
  List<Expense> _expenses = const [];
  ({
    double cashSales,
    double cardSales,
    double cashRefunds,
    double expenses,
    double supplierPayments,
    double reloadPurchases,
  })? _drawer;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _date = DateTime(now.year, now.month, now.day);
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);

    final (start, end) = DatabaseService.dayRange(_date);
    final reports = context.read<ReportsProvider>();
    final expenses = context.read<ExpenseProvider>();

    // All four reads are independent; run them together so switching days is
    // instant even on a large database.
    final results = await Future.wait([
      reports.getSalesByDateRange(start, end),
      expenses.getExpensesByDateRange(start, end),
      DatabaseService().getCashDrawerSummary(start, end),
    ]);

    if (!mounted) return;
    setState(() {
      _sales = results[0] as List<Sale>;
      _expenses = results[1] as List<Expense>;
      _drawer = results[2]
          as ({
            double cashSales,
            double cardSales,
            double cashRefunds,
            double expenses,
            double supplierPayments,
            double reloadPurchases,
          });
      _loading = false;
    });
  }

  void _shiftDay(int days) {
    setState(() => _date = _date.add(Duration(days: days)));
    _load();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(now.year - 3),
      lastDate: DateTime(now.year, now.month, now.day),
      helpText: 'Pick a day',
    );
    if (picked == null || !mounted) return;
    setState(() => _date = DateTime(picked.year, picked.month, picked.day));
    _load();
  }

  // ---------------------------------------------------------------------------
  // Derivations
  // ---------------------------------------------------------------------------

  double get _revenue =>
      _sales.fold(0.0, (sum, s) => sum + s.totalAmount) -
      (_drawer?.cashRefunds ?? 0);

  double get _items =>
      _sales.fold(0.0, (sum, s) => sum + s.items.fold(0.0, (a, i) => a + i.quantity));

  /// What the drawer should hold from this day's trading: cash in, less every
  /// cash payment out. Card money never touches the till, so it is excluded.
  double get _drawerCash =>
      (_drawer?.cashSales ?? 0) -
      (_drawer?.cashRefunds ?? 0) -
      (_drawer?.expenses ?? 0) -
      (_drawer?.supplierPayments ?? 0) -
      (_drawer?.reloadPurchases ?? 0);

  int get _cashBills => _sales.where((s) => _isCash(s)).length;
  int get _cardBills => _sales.where((s) => !_isCash(s)).length;

  bool _isCash(Sale s) {
    if (s.cashAmount > 0 || s.cardAmount > 0) return s.cardAmount <= 0;
    return s.paymentMethod.toLowerCase().contains('cash');
  }

  String get _dateLabel => DateFormat('EEEE, d MMMM yyyy').format(_date);

  bool get _isToday {
    final now = DateTime.now();
    return _date.year == now.year &&
        _date.month == now.month &&
        _date.day == now.day;
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildPicker(),
        const SizedBox(height: AppSpacing.md),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 80),
            child: Center(child: CircularProgressIndicator()),
          )
        else ...[
          _buildSummary(),
          const SizedBox(height: AppSpacing.md),
          _buildDrawer(),
          const SizedBox(height: AppSpacing.md),
          _buildExpenses(),
          const SizedBox(height: AppSpacing.md),
          _buildBills(),
        ],
      ],
    );

    if (widget.embedded) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpacing.lg),
        child: body,
      );
    }
    return Scaffold(
      backgroundColor: context.appColors.canvas,
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          children: [
            DashboardHeroPanel(
              eyebrow: 'Finance',
              title: 'Sales by Day',
              subtitle: 'Inspect daily takings, bills, and payment breakdowns',
              icon: Icons.calendar_month_outlined,
              badge: 'Daily',
              actions: [
                HeroPrimaryButton(
                  icon: Icons.refresh_rounded,
                  label: 'Refresh',
                  onPressed: _loading ? null : _load,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            body,
          ],
        ),
      ),
    );
  }

  Widget _buildPicker() {
    final colors = context.appColors;
    final t = context.typography;
    return GroceryCard(
      child: Row(
        children: [
          IconButton(
            tooltip: 'Previous day',
            onPressed: _loading ? null : () => _shiftDay(-1),
            icon: const Icon(Icons.chevron_left),
          ),
          Expanded(
            child: InkWell(
              onTap: _loading ? null : _pickDate,
              borderRadius: AppRadius.controlRadius,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                child: Column(
                  children: [
                    Text(
                      _isToday ? 'Today' : DateFormat('EEE').format(_date),
                      style: t.caption.copyWith(color: colors.textTertiary),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      DateFormat('d MMM yyyy').format(_date),
                      textAlign: TextAlign.center,
                      style: t.title.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.calendar_today,
                            size: 12, color: colors.textTertiary),
                        const SizedBox(width: 4),
                        Text('Tap to pick any date',
                            style: t.caption
                                .copyWith(color: colors.textTertiary)),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          // Looking ahead is meaningless, so Next stops at today.
          IconButton(
            tooltip: 'Next day',
            onPressed: (_loading || _isToday) ? null : () => _shiftDay(1),
            icon: const Icon(Icons.chevron_right),
          ),
        ],
      ),
    );
  }

  Widget _buildSummary() {
    final colors = context.appColors;
    final t = context.typography;
    final drawer = _drawer;

    return GroceryCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_dateLabel, style: t.title.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: AppSpacing.md),
          Row(
            children: [
              _stat(context, 'Takings', AppMoney.format(_revenue),
                  Icons.payments_outlined, colors.primary),
              _stat(context, 'Bills', AppMoney.integer(_sales.length),
                  Icons.receipt_long_outlined, colors.info),
              _stat(context, 'Items sold', AppMoney.integer(_items),
                  Icons.shopping_basket_outlined, colors.info),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Row(
            children: [
              _stat(context, 'Cash bills', AppMoney.integer(_cashBills),
                  Icons.point_of_sale_outlined, colors.success),
              _stat(context, 'Card bills', AppMoney.integer(_cardBills),
                  Icons.credit_card_outlined, colors.warning),
              _stat(
                context,
                'Avg bill',
                _sales.isEmpty
                    ? AppMoney.format(0)
                    : AppMoney.format(_revenue / _sales.length),
                Icons.trending_up,
                colors.textSecondary,
              ),
            ],
          ),
          if (drawer != null && (drawer.cashSales > 0 || drawer.cardSales > 0)) ...[
            const Divider(height: AppSpacing.xl),
            Text('How it was paid',
                style: t.label.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: AppSpacing.xs),
            _kv(context, 'Cash', AppMoney.format(drawer.cashSales)),
            _kv(context, 'Card', AppMoney.format(drawer.cardSales)),
          ],
        ],
      ),
    );
  }

  Widget _stat(BuildContext context, String label, String value, IconData icon,
      Color color) {
    final t = context.typography;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  style: t.caption.copyWith(color: context.appColors.textTertiary),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(value,
              style: t.title.copyWith(fontWeight: FontWeight.w700),
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
        ],
      ),
    );
  }

  Widget _buildDrawer() {
    final colors = context.appColors;
    final t = context.typography;
    final d = _drawer;
    if (d == null) return const SizedBox.shrink();

    final paidOut = d.cashRefunds + d.expenses + d.supplierPayments + d.reloadPurchases;

    return GroceryCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.account_balance_wallet_outlined,
                  size: 18, color: colors.success),
              const SizedBox(width: 6),
              Text('Cash drawer for this day',
                  style: t.label.copyWith(fontWeight: FontWeight.w700)),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          _kv(context, 'Cash taken', AppMoney.format(d.cashSales)),
          if (d.cashRefunds > 0)
            _kv(context, 'Cash refunds paid out', '- ${AppMoney.format(d.cashRefunds)}'),
          if (d.expenses > 0)
            _kv(context, 'Expenses paid', '- ${AppMoney.format(d.expenses)}'),
          if (d.supplierPayments > 0)
            _kv(context, 'Paid to suppliers',
                '- ${AppMoney.format(d.supplierPayments)}'),
          if (d.reloadPurchases > 0)
            _kv(context, 'Reload top-ups bought',
                '- ${AppMoney.format(d.reloadPurchases)}'),
          const Divider(height: AppSpacing.lg),
          Row(
            children: [
              Expanded(
                child: Text('Expected in the drawer',
                    style: t.label.copyWith(fontWeight: FontWeight.w700)),
              ),
              Text(
                AppMoney.format(_drawerCash),
                style: t.title.copyWith(
                  fontWeight: FontWeight.w800,
                  color: _drawerCash >= 0 ? colors.success : colors.danger,
                ),
              ),
            ],
          ),
          if (paidOut == 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('No cash was paid out on this day.',
                  style: t.caption.copyWith(color: colors.textTertiary)),
            ),
          const SizedBox(height: 4),
          Text(
            'Card takings are not part of the drawer: card money never sits in '
            'the till.',
            style: t.caption.copyWith(color: colors.textTertiary),
          ),
          const SizedBox(height: AppSpacing.sm),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: colors.canvas,
              borderRadius: AppRadius.controlRadius,
              border: Border.all(color: colors.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Balance check',
                    style: t.caption.copyWith(
                        fontWeight: FontWeight.w700,
                        color: colors.textSecondary)),
                const SizedBox(height: 4),
                Text(
                  'Cash counted in drawer + Paid out (${AppMoney.format(d.cashRefunds + d.expenses + d.supplierPayments + d.reloadPurchases)}) = Cash taken (${AppMoney.format(d.cashSales)})',
                  style: t.caption.copyWith(color: colors.textSecondary),
                ),
                Text(
                  'Cash taken + Card takings (${AppMoney.format(d.cardSales)}) = Total sales (${AppMoney.format(d.cashSales + d.cardSales)})',
                  style: t.caption.copyWith(color: colors.textSecondary),
                ),
                Text(
                  'If cash counted matches "Expected in the drawer", the day balances.',
                  style: t.caption.copyWith(color: colors.textTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildExpenses() {
    final colors = context.appColors;
    final t = context.typography;
    final total = _expenses.fold<double>(0, (s, e) => s + e.amount);

    return GroceryCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.receipt_outlined, size: 18, color: colors.danger),
              const SizedBox(width: 6),
              Text('Expenses on this day',
                  style: t.label.copyWith(fontWeight: FontWeight.w700)),
              const Spacer(),
              Text(AppMoney.format(total),
                  style: t.label.copyWith(
                      fontWeight: FontWeight.w800, color: colors.danger)),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          if (_expenses.isEmpty)
            Text('No expenses were recorded on this day.',
                style: t.caption.copyWith(color: colors.textTertiary))
          else
            for (final e in _expenses)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        e.description.isEmpty ? '(no description)' : e.description,
                        style: t.body,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Text(e.category.isEmpty ? 'Other' : e.category,
                        style: t.caption.copyWith(color: colors.textTertiary)),
                    const SizedBox(width: AppSpacing.sm),
                    Text(AppMoney.format(e.amount),
                        style: t.body.copyWith(fontWeight: FontWeight.w600)),
                  ],
                ),
              ),
        ],
      ),
    );
  }

  Widget _kv(BuildContext context, String label, String value) {
    final t = context.typography;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(child: Text(label, style: t.body)),
          Text(value, style: t.body.copyWith(fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }

  Widget _buildBills() {
    final colors = context.appColors;
    final t = context.typography;

    if (_sales.isEmpty) {
      return GroceryCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Bills', style: t.label.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: AppSpacing.sm),
            Text(
              'No bills were rung up on ${DateFormat('d MMM yyyy').format(_date)}.',
              style: t.body.copyWith(color: colors.textTertiary),
            ),
          ],
        ),
      );
    }

    return GroceryCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Bills (${_sales.length})',
              style: t.label.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: AppSpacing.xs),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              headingTextStyle:
                  t.caption.copyWith(fontWeight: FontWeight.w700),
              dataTextStyle: t.body,
              columns: const [
                DataColumn(label: Text('Time')),
                DataColumn(label: Text('Bill')),
                DataColumn(label: Text('Cashier')),
                DataColumn(label: Text('Payment')),
                DataColumn(label: Text('Items'), numeric: true),
                DataColumn(label: Text('Total'), numeric: true),
              ],
              rows: [
                for (final s in _sales)
                  DataRow(cells: [
                    DataCell(Text(DateFormat('HH:mm').format(s.saleDate))),
                    DataCell(Text(s.invoiceLabel)),
                    DataCell(Text(s.cashierName)),
                    DataCell(Text(s.paymentMethod)),
                    DataCell(Text(AppMoney.integer(
                        s.items.fold<double>(0, (a, i) => a + i.quantity)))),
                    DataCell(Text(AppMoney.format(s.totalAmount))),
                  ]),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
