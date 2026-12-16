import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../../data/database/database_service.dart';
import '../../../data/models/expense.dart';
import '../../../data/models/product_batch.dart';
import '../../../data/models/reload_card.dart';
import '../../../data/models/refund_return.dart';
import '../../../data/models/sale.dart';
import '../../../data/models/supplier_payment.dart';
import '../../../data/models/wastage.dart';
import '../../../data/services/print_service.dart';
import '../../providers/settings_provider.dart';
import '../../theme/app_colors.dart';
import '../../widgets/custom_widgets.dart';

/// Printable history reports: expired items, reload cards, wastage and
/// expenses, each scoped to a single day or a whole month like the main
/// reports. Loads straight from the local database and prints to the shop's
/// configured thermal printer.
class HistoryReportsPanel extends StatefulWidget {
  const HistoryReportsPanel({super.key});

  @override
  State<HistoryReportsPanel> createState() => _HistoryReportsPanelState();
}

class _HistoryReportsPanelState extends State<HistoryReportsPanel> {
  final DatabaseService _db = DatabaseService();

  bool _monthly = false;
  DateTime _date = DateTime.now();

  Map<String, dynamic>? _wastageReport;
  List<Expense> _expenses = const [];
  List<ReloadCard> _reloads = const [];
  List<(ProductBatch, String)> _expiryRows = const [];
  List<Sale> _sales = const [];
  List<RefundReturn> _refunds = const [];
  List<SupplierPayment> _supplierPayments = const [];
  Map<String, double> _stock = const {'count': 0, 'units': 0, 'value': 0};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  (DateTime, DateTime) get _range {
    if (_monthly) {
      final start = DateTime(_date.year, _date.month, 1);
      final end = (_date.month == 12)
          ? DateTime(_date.year + 1, 1, 1)
          : DateTime(_date.year, _date.month + 1, 1);
      return (start, end);
    }
    final start = DateTime(_date.year, _date.month, _date.day);
    return (start, start.add(const Duration(days: 1)));
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final range = _range;
    try {
      final results = await Future.wait([
        _db.getWastageReport(range.$1, range.$2),
        _db.getExpensesByDateRange(range.$1, range.$2),
        _db.getAllReloadCards(),
        _db.getExpiryOverview(),
        _db.getSalesByDateRange(range.$1, range.$2),
        _db.getRefundsByDateRange(range.$1, range.$2),
        _db.getStockSummary(),
        _db.getAllSupplierPayments(),
      ]);
      if (!mounted) return;
      setState(() {
        _wastageReport = results[0] as Map<String, dynamic>;
        _expenses = (results[1] as List).cast<Expense>();
        _reloads = (results[2] as List).cast<ReloadCard>();
        _expiryRows = (results[3] as List)
            .cast<(ProductBatch, String)>();
        _sales = (results[4] as List).cast<Sale>();
        _refunds = (results[5] as List).cast<RefundReturn>();
        _stock = (results[6] as Map).cast<String, double>();
        _supplierPayments =
            (results[7] as List).cast<SupplierPayment>();
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  static DateTime _dayStart(DateTime d) => DateTime(d.year, d.month, d.day);

  static int daysLeft(DateTime expiry) =>
      _dayStart(expiry).difference(_dayStart(DateTime.now())).inDays;

  List<(ProductBatch, String)> get _expiringRows => _expiryRows
      .where((row) {
        final expiry = row.$1.expiryDate;
        if (expiry == null) return false;
        final days = daysLeft(expiry);
        return days <= 30;
      })
      .toList();

  List<ReloadCard> get _reloadsInRange {
    final range = _range;
    return _reloads.where((c) {
      final stamp = c.usedAt;
      return !stamp.isBefore(range.$1) && stamp.isBefore(range.$2);
    }).toList();
  }

  /// Reload totals for the period, shared by the tile and the printed report.
  _ReloadSummary get _reloadSummary => _ReloadSummary.of(_reloadsInRange);

  String get _reloadSubtitle {
    final s = _reloadSummary;
    if (s.boughtCount + s.soldCount == 0) {
      return 'No reload activity in period';
    }
    final sign = s.profit < 0 ? 'loss' : 'profit';
    return '${s.soldCount} sold · ${s.stockCount} left · '
        'Rs. ${_money(s.profit.abs())} $sign';
  }

  Iterable<String> get _reloadPreview {
    final s = _reloadSummary;
    if (s.boughtCount + s.soldCount == 0) return const [];
    final lines = <String>[
      'Bought: ${s.boughtCount} cards · Rs. ${_money(s.boughtValue)} '
          '(cost Rs. ${_money(s.boughtCost)})',
      'Sold: ${s.soldCount} cards · Rs. ${_money(s.soldValue)} '
          '(cost Rs. ${_money(s.soldCost)})',
      'Reload ${s.profit < 0 ? 'loss' : 'profit'}: '
          'Rs. ${_money(s.profit.abs())}',
      'Still in stock: ${s.stockCount} cards · Rs. ${_money(s.remainingValue)}',
    ];
    return lines;
  }

  /// Cash and stock totals for the period, backing the cashier balance card.
  _CashBalance get _cashBalance {
    var cashSales = 0.0;
    var cardSales = 0.0;
    var salesTotal = 0.0;
    for (final sale in _sales) {
      // Same rule as the dashboard drawer: the till keeps the bill total minus
      // the card part, never the gross note tendered (change is handed back).
      if (sale.cashAmount > 0 || sale.cardAmount > 0) {
        final kept = sale.totalAmount - sale.cardAmount;
        cashSales += kept > 0 ? kept : 0;
        cardSales += sale.cardAmount;
      } else {
        // Legacy bills with no cash/card split: go by the payment method so
        // the printed sheet always agrees with the dashboard.
        final method = sale.paymentMethod.toLowerCase();
        if (method.contains('cash')) {
          cashSales += sale.totalAmount;
        } else if (method.contains('card')) {
          cardSales += sale.totalAmount;
        }
      }
      salesTotal += sale.totalAmount;
    }

    // Only refunds that were actually processed hand cash back out of the
    // drawer; a pending one has not moved money yet.
    var cashRefunds = 0.0;
    for (final refund in _refunds) {
      final processed = refund.status.toLowerCase() == 'processed';
      final isCash = refund.refundMethod.toLowerCase() == 'cash';
      if (processed && isCash) {
        cashRefunds += refund.totalRefundAmount;
      }
    }

    var expenses = 0.0;
    for (final expense in _expenses) {
      expenses += expense.amount;
    }

    // Cash paid to suppliers in the period. A cheque is drawn on the bank, so
    // it never leaves the till.
    var supplierPayments = 0.0;
    for (final payment in _supplierPayments) {
      final inRange = !payment.paymentDate.isBefore(_range.$1) &&
          payment.paymentDate.isBefore(_range.$2);
      if (inRange && !payment.isCheque) {
        supplierPayments += payment.amount;
      }
    }

    // Reload bought with cash out of the drawer in the period. Bank purchases
    // and legacy rows with no recorded source are left out — exactly the rule
    // the dashboard uses, so the paper and the screen agree.
    var reloadPurchases = 0.0;
    for (final card in _reloads) {
      final inRange = !card.createdAt.isBefore(_range.$1) &&
          card.createdAt.isBefore(_range.$2);
      if (inRange && card.status == 'bought' && card.paidFrom == 'cash') {
        reloadPurchases += card.cost;
      }
    }

    final reload = _reloadSummary;
    return _CashBalance(
      cashSales: cashSales,
      cardSales: cardSales,
      salesTotal: salesTotal,
      transactions: _sales.length,
      cashRefunds: cashRefunds,
      expenses: expenses,
      supplierPayments: supplierPayments,
      reloadPurchases: reloadPurchases,
      reloadProfit: reload.profit,
      reloadStockValue: reload.remainingValue,
      stockUnits: _stock['units'] ?? 0,
      stockValue: _stock['value'] ?? 0,
      stockCount: _stock['count'] ?? 0,
    );
  }

  // ------------------------------------------------------------------------
  // Printing
  // ------------------------------------------------------------------------

  Future<void> _send(String text) async {
    final colors = context.appColors;
    final settings = context.read<SettingsProvider>().settings;
    final printService = PrintService();
    final printers = printService.listPrinters();
    final printerName =
        printService.selectPrinter(printers, settings.printerName);
    if (!mounted) return;
    if (printerName.isEmpty) {
      showTopSnackBar(
        context,
        SnackBar(
          content: const Text('No printer found. Install your printer first.'),
          backgroundColor: colors.danger,
        ),
      );
      return;
    }
    final ok = printService.printReport(
      text,
      printerName,
      paperWidthMm: settings.paperWidth,
    );
    if (!mounted) return;
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(ok
            ? 'Report printed successfully'
            : 'Print failed: ${printService.lastPrintError ?? 'Unknown error'}'),
        backgroundColor: ok ? colors.success : colors.danger,
      ),
    );
  }

  int get _cols {
    final settings = context.read<SettingsProvider>().settings;
    return settings.paperWidth >= 72 ? 48 : 32;
  }

  String _center(String text) {
    final cols = _cols;
    if (text.length >= cols) return text.substring(0, cols);
    final pad = ((cols - text.length) / 2).ceil();
    return '${' ' * pad}$text';
  }

  String _pair(String label, String value) {
    final cols = _cols;
    final avail = cols - value.length;
    if (avail <= 0) {
      return value.length > cols ? value.substring(0, cols) : value;
    }
    final lbl = label.length > avail ? label.substring(0, avail) : label;
    return lbl.padRight(avail) + value;
  }

  String _rule() => '=' * _cols;

  String _dash() => '-' * _cols;

  String _header(String title, String period) {
    final settings = context.read<SettingsProvider>().settings;
    final text = StringBuffer()
      ..writeln(_center(settings.shopName.toUpperCase()))
      ..writeln(_center(settings.address))
      ..writeln(_center('Tel: ${settings.phone}'))
      ..writeln(_rule())
      ..writeln(_center(title))
      ..writeln(_center(period));
    return text.toString();
  }

  String _footer() {
    final text = StringBuffer()
      ..writeln(_rule())
      ..writeln(_center('End of Report'))
      ..writeln('')
      ..writeln(_center('System developed by'))
      ..writeln(_center(PrintService.developerName))
      ..writeln(_center('Tel: ${PrintService.developerPhone}'))
      ..writeln(_center(PrintService.developerEmail));
    return text.toString();
  }

  String get _periodLabel {
    if (_monthly) {
      return DateFormat('MMM yyyy').format(DateTime(_date.year, _date.month));
    }
    return DateFormat('yyyy-MM-dd').format(_date);
  }

  void _printExpired() async {
    final rows = _expiringRows;
    final buffer = StringBuffer(_header('EXPIRED ITEMS REPORT',
        'As of ${DateFormat('yyyy-MM-dd').format(DateTime.now())}'))
      ..writeln(_pair('Items', '${rows.length}'));
    var units = 0.0;
    for (final row in rows) {
      units += row.$1.quantity;
      final expiry = row.$1.expiryDate!;
      final days = daysLeft(expiry);
      final daysLabel = days < 0 ? 'expired' : days == 0 ? 'today' : '$days d';
      buffer
        ..writeln(_dash())
        ..writeln('${row.$2}  [${row.$1.batchNumber}]')
        ..writeln(_pair(
          '  ${DateFormat('yyyy-MM-dd').format(expiry)} ($daysLabel)',
          '${fmtQty(row.$1.quantity)} u',
        ));
    }
    buffer
      ..writeln(_rule())
      ..writeln(_pair('Total units', fmtQty(units)))
      ..writeln(_footer());
    await _send(buffer.toString());
  }

  /// Prints the RELOAD SUMMARY for the period: how much reload was bought,
  /// how much was sold, what is left in stock and the profit/loss on it —
  /// broken down per supplier.
  ///
  /// This deliberately does NOT list every card. The client asked for the
  /// reload report to read like a reload profit/loss statement ("print the
  /// reload total profit loss, not the every transaction"), so the previous
  /// one-line-per-card dump was replaced with totals.
  void _printReloads() async {
    final rows = _reloadsInRange;
    final settings = context.read<SettingsProvider>().settings;
    final symbol = settings.currencySymbol;
    final s = _ReloadSummary.of(rows);

    final buffer = StringBuffer(_header('RELOAD SUMMARY', _periodLabel))
      ..writeln(_center('RELOAD PROFIT / LOSS'))
      ..writeln(_rule())
      ..writeln(_pair('Bought (cards)', '${s.boughtCount}'))
      ..writeln(_pair('Bought value', '$symbol ${_money(s.boughtValue)}'))
      ..writeln(_pair('Purchase cost', '$symbol ${_money(s.boughtCost)}'))
      ..writeln(_dash())
      ..writeln(_pair('Sold (cards)', '${s.soldCount}'))
      ..writeln(_pair('Sales value', '$symbol ${_money(s.soldValue)}'))
      ..writeln(_pair('Cost of sold', '$symbol ${_money(s.soldCost)}'))
      ..writeln(_dash())
      ..writeln(_pair(
          s.profit < 0 ? 'RELOAD LOSS' : 'RELOAD PROFIT',
          '$symbol ${_money(s.profit.abs())}'
              '${s.profit < 0 ? ' (loss)' : ''}'))
      ..writeln(_rule())
      ..writeln(_center('STILL IN STOCK'))
      ..writeln(_dash())
      ..writeln(_pair('Cards left', '${s.stockCount}'))
      ..writeln(_pair('Value left', '$symbol ${_money(s.remainingValue)}'))
      ..writeln(_pair('Cost left', '$symbol ${_money(s.remainingCost)}'));

    if (s.bySupplier.length > 1 || !s.bySupplier.containsKey('(none)')) {
      buffer
        ..writeln(_rule())
        ..writeln(_center('BY SUPPLIER'))
        ..writeln(_dash());
      final entries = s.bySupplier.entries.toList()
        ..sort((a, b) => b.value[3].compareTo(a.value[3]));
      for (final e in entries) {
        final v = e.value;
        final p = v[3] - v[4];
        buffer
          ..writeln(_center(e.key))
          ..writeln(
              _pair('  Bought', '${v[0].toInt()} / $symbol ${_money(v[1])}'))
          ..writeln(_pair('  Sold', '${v[2].toInt()} / $symbol ${_money(v[3])}'))
          ..writeln(_pair('  ${p < 0 ? 'Loss' : 'Profit'}',
              '$symbol ${_money(p.abs())}'));
      }
    }

    buffer
      ..writeln(_rule())
      ..writeln(_pair('Transactions in period', '${rows.length}'))
      ..writeln(_footer());
    await _send(buffer.toString());
  }

  /// Two-decimal money with thousands separators, e.g. `19,587.00`.
  String _money(double v) {
    final negative = v < 0;
    final text = v.abs().toStringAsFixed(2);
    final dot = text.indexOf('.');
    final whole = text.substring(0, dot);
    final frac = text.substring(dot);
    final out = StringBuffer();
    for (var i = 0; i < whole.length; i++) {
      if (i > 0 && (whole.length - i) % 3 == 0) out.write(',');
      out.write(whole[i]);
    }
    return '${negative ? '-' : ''}$out$frac';
  }

  /// Prints the cashier balance sheet: the cash the drawer should hold for the
  /// period, the card takings, the reload profit/loss and the stock value, so
  /// the till and the shelves can both be checked from one piece of paper.
  void _printBalance() async {
    final symbol = context.read<SettingsProvider>().settings.currencySymbol;
    final b = _cashBalance;
    final buffer = StringBuffer(_header('CASHIER BALANCE', _periodLabel))
      ..writeln(_center('TILL CASH'))
      ..writeln(_rule())
      ..writeln(_pair('Cash sales', '$symbol ${_money(b.cashSales)}'))
      ..writeln(_pair('Cash refunds', '- $symbol ${_money(b.cashRefunds)}'))
      ..writeln(_pair('Expenses paid', '- $symbol ${_money(b.expenses)}'))
      ..writeln(_pair(
          'Supplier payments', '- $symbol ${_money(b.supplierPayments)}'))
      ..writeln(_pair(
          'Reload bought (cash)', '- $symbol ${_money(b.reloadPurchases)}'))
      ..writeln(_dash())
      ..writeln(_pair('EXPECTED IN DRAWER',
          '$symbol ${_money(b.expectedCash)}'))
      ..writeln(_rule())
      ..writeln(_center('CARD'))
      ..writeln(_dash())
      ..writeln(_pair('Card sales', '$symbol ${_money(b.cardSales)}'))
      ..writeln(_pair('Total sales', '$symbol ${_money(b.salesTotal)}'))
      ..writeln(_pair('Transactions', '${b.transactions}'))
      ..writeln(_rule())
      ..writeln(_center('RELOAD'))
      ..writeln(_dash())
      ..writeln(_pair('Reload profit', '$symbol ${_money(b.reloadProfit)}'))
      ..writeln(_pair(
          'Reload in stock', '$symbol ${_money(b.reloadStockValue)}'))
      ..writeln(_rule())
      ..writeln(_center('STOCK ON THE SHELVES'))
      ..writeln(_dash())
      ..writeln(_pair('Products listed', '${b.stockCount.toInt()}'))
      ..writeln(_pair('Units on hand', fmtQty(b.stockUnits)))
      ..writeln(_pair(
          'Stock value (at cost)', '$symbol ${_money(b.stockValue)}'))
      ..writeln(_rule())
      ..writeln(_center('COUNT THE DRAWER'))
      ..writeln(_dash())
      ..writeln(_pair('Counted cash', '$symbol ____________'))
      ..writeln(_pair('Expected cash', '$symbol ${_money(b.expectedCash)}'))
      ..writeln(_pair('Difference', '$symbol ____________'))
      ..writeln(_footer());
    await _send(buffer.toString());
  }

  void _printWastage() async {
    final report = _wastageReport;
    if (report == null) return;
    final wastages = (report['wastages'] as List).cast<Wastage>();
    final settings = context.read<SettingsProvider>().settings;
    final symbol = settings.currencySymbol;
    // Break-bulk stock lives in boxes; show loose losses as pieces on the
    // printed sheet instead of decimals like "0.3 u".
    final products = await _db.getAllProducts();
    final productById = {for (final p in products) p.id: p};
    final buffer = StringBuffer(_header('WASTAGE REPORT', _periodLabel));
    for (final w in wastages) {
      final product = productById[w.productId];
      final qtyLabel = product != null && product.isBreakBulk
          ? product.stockLabel(w.quantity)
          : '${fmtQty(w.quantity)} u';
      buffer
        ..writeln(_dash())
        ..writeln(_pair(
            '${DateFormat('yyyy-MM-dd').format(w.wastageDate)} ${w.productName}',
            qtyLabel))
        ..writeln(_pair('  ${w.reason}', '$symbol ${w.lossValue.toStringAsFixed(2)}'));
    }
    buffer
      ..writeln(_rule())
      ..writeln(_pair('Total units', fmtQty(report['totalUnits'] as num)))
      ..writeln(_pair('Total loss',
          '$symbol ${(report['totalLoss'] as num).toStringAsFixed(2)}'))
      ..writeln(_footer());
    await _send(buffer.toString());
  }

  void _printExpenses() async {
    final settings = context.read<SettingsProvider>().settings;
    final symbol = settings.currencySymbol;
    final buffer = StringBuffer(_header('EXPENSE REPORT', _periodLabel));
    var total = 0.0;
    for (final e in _expenses) {
      total += e.amount;
      buffer
        ..writeln(_dash())
        ..writeln(
            '${DateFormat('yyyy-MM-dd HH:mm').format(e.expenseDate)} '
            '${e.description}')
        ..writeln(_pair('  ${e.category}', '$symbol ${e.amount.toStringAsFixed(2)}'));
    }
    buffer
      ..writeln(_rule())
      ..writeln(_pair('Total expenses',
          '$symbol ${total.toStringAsFixed(2)}'))
      ..writeln(_footer());
    await _send(buffer.toString());
  }

  // ------------------------------------------------------------------------
  // UI
  // ------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GroceryCard(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  _monthly
                      ? 'Month: ${DateFormat('MMM yyyy').format(DateTime(_date.year, _date.month))}'
                      : 'Date: ${DateFormat('MMM dd, yyyy').format(_date)}',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment(value: false, label: Text('Daily')),
                        ButtonSegment(value: true, label: Text('Monthly')),
                      ],
                      selected: {_monthly},
                      onSelectionChanged: (value) {
                        setState(() => _monthly = value.first);
                        _load();
                      },
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      tooltip: 'Choose date / month',
                      icon: const Icon(Icons.calendar_today),
                      onPressed: () async {
                        final picked = await showDatePicker(
                          context: context,
                          initialDate: _date,
                          firstDate: DateTime(2020),
                          lastDate: DateTime.now(),
                        );
                        if (picked != null) {
                          setState(() => _date = picked);
                          _load();
                        }
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          if (_loading)
            const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: CircularProgressIndicator(),
              ),
            )
          else ...[
            _reportCard(
              icon: Icons.event_busy,
              color: colors.danger,
              title: 'Expired Items',
              subtitle:
                  '${_expiringRows.length} items expired or due within 30 days '
                  '(${fmtQty(_expiringRows.fold<double>(0, (a, r) => a + r.$1.quantity))} units)',
              onPrint: _printExpired,
              preview: _expiringRows.take(6).map(
                (r) => '${r.$2} [${r.$1.batchNumber}] '
                    '${DateFormat('yyyy-MM-dd').format(r.$1.expiryDate!)} '
                    '— ${fmtQty(r.$1.quantity)} u',
              ),
            ),
            _reportCard(
              icon: Icons.sim_card_outlined,
              color: colors.primary,
              title: 'Reload Profit / Loss',
              subtitle: _reloadSubtitle,
              onPrint: _printReloads,
              preview: _reloadPreview,
            ),
            _reportCard(
              icon: Icons.delete_sweep,
              color: colors.warning,
              title: 'Wastage',
              subtitle:
                  '$wastageCount records '
                  '· ${fmtQty(totalWastageUnits)} units '
                  '· Rs. ${totalWastageLoss.toStringAsFixed(2)} loss',
              onPrint: _printWastage,
              preview: wastagePreview,
            ),
            _reportCard(
              icon: Icons.money_off,
              color: colors.accent,
              title: 'Expenses',
              subtitle:
                  '${_expenses.length} records '
                  '· Rs. ${_expenses.fold<double>(0, (a, e) => a + e.amount).toStringAsFixed(2)} total',
              onPrint: _printExpenses,
              preview: _expenses.take(6).map(
                (e) =>
                    '${DateFormat('yyyy-MM-dd').format(e.expenseDate)} '
                    '${e.description} — Rs. ${e.amount.toStringAsFixed(2)}',
              ),
            ),
            _reportCard(
              icon: Icons.account_balance,
              color: colors.primary,
              title: 'Cashier Balance',
              subtitle: _balanceSubtitle,
              onPrint: _printBalance,
              preview: _balancePreview,
            ),
          ],
        ],
      ),
    );
  }

  // Helpers referenced above keep the build method readable.
  Map<String, dynamic>? get report => _wastageReport;
  int get wastageCount =>
      ((report?['wastages'] as List?) ?? const []).length;
  double get totalWastageUnits =>
      ((report?['totalUnits'] as num?) ?? 0).toDouble();
  double get totalWastageLoss =>
      ((report?['totalLoss'] as num?) ?? 0).toDouble();
  Iterable<String> get wastagePreview => ((report?['wastages'] as List?) ?? const [])
      .cast<dynamic>()
      .take(6)
      .map((w) {
        final ww = w as Wastage;
        return '${DateFormat('yyyy-MM-dd').format(ww.wastageDate)} '
            '${ww.productName} — ${fmtQty(ww.quantity)} u '
            '(Rs. ${ww.lossValue.toStringAsFixed(2)})';
      });

  String get _balanceSubtitle {
    final b = _cashBalance;
    if (_sales.isEmpty &&
        _expenses.isEmpty &&
        _reloads.isEmpty &&
        _supplierPayments.isEmpty) {
      return 'Expected drawer: Rs. ${_money(b.expectedCash)}';
    }
    final cashLabel = 'cash Rs. ${_money(b.expectedCash)}';
    final cardLabel = 'card Rs. ${_money(b.cardSales)}';
    return 'Till: $cashLabel · Card: $cardLabel · '
        'Stock: ${fmtQty(b.stockUnits)} @ Rs. ${_money(b.stockValue)}';
  }

  Iterable<String> get _balancePreview {
    final b = _cashBalance;
    return [
      'Cash sales: Rs. ${_money(b.cashSales)}  (rfd Rs. ${_money(b.cashRefunds)})',
      'Paid out: expenses Rs. ${_money(b.expenses)} · '
          'suppliers Rs. ${_money(b.supplierPayments)} · '
          'reload Rs. ${_money(b.reloadPurchases)}',
      'Expected in drawer: Rs. ${_money(b.expectedCash)}',
      'Reload: ${b.reloadProfit < 0 ? 'loss' : 'profit'} Rs. ${_money(b.reloadProfit)} · '
          'in stock Rs. ${_money(b.reloadStockValue)}',
      'Stock: ${fmtQty(b.stockUnits)} units · Rs. ${_money(b.stockValue)}',
    ];
  }

  Widget _reportCard({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    required VoidCallback onPrint,
    required Iterable<String> preview,
  }) {
    final colors = context.appColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: GroceryCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: color, size: 26),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
                      Text(
                        subtitle,
                        style: TextStyle(
                          color: colors.textSecondary,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  onPressed: onPrint,
                  icon: const Icon(Icons.print, size: 18),
                  label: const Text('Print'),
                ),
              ],
            ),
            if (preview.isNotEmpty) ...[
              const SizedBox(height: 10),
              const Divider(height: 1),
              const SizedBox(height: 6),
              for (final line in preview.take(4))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Text(
                    line,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.textSecondary,
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Totals behind the reload profit/loss report.
///
/// Shared by the printed summary and the on-screen tile so the two can never
/// disagree about what the shop earned on reload.
class _ReloadSummary {
  _ReloadSummary({
    required this.boughtCount,
    required this.boughtValue,
    required this.boughtCost,
    required this.soldCount,
    required this.soldValue,
    required this.soldCost,
    required this.bySupplier,
  });

  final int boughtCount;
  final double boughtValue; // face value of every card bought from the ISP
  final double boughtCost; // what the shop paid for those cards
  final int soldCount;
  final double soldValue; // what customers paid for the sold cards
  final double soldCost; // what those sold cards cost the shop

  /// supplier -> [boughtCount, boughtValue, soldCount, soldValue, soldCost]
  final Map<String, List<double>> bySupplier;

  /// Selling value minus the cost of the cards that were sold. Reload cards
  /// are bought and sold at (usually) nearly the same price, so this is the
  /// margin the shop actually keeps.
  double get profit => soldValue - soldCost;

  double get remainingValue => boughtValue - soldValue;
  double get remainingCost => boughtCost - soldCost;
  int get stockCount => boughtCount - soldCount;

  factory _ReloadSummary.of(List<ReloadCard> cards) {
    var boughtCount = 0;
    var soldCount = 0;
    var boughtValue = 0.0;
    var boughtCost = 0.0;
    var soldValue = 0.0;
    var soldCost = 0.0;
    final bySupplier = <String, List<double>>{};

    for (final c in cards) {
      final key = c.supplier.trim().isEmpty ? '(none)' : c.supplier.trim();
      final bucket = bySupplier.putIfAbsent(key, () => List.filled(5, 0.0));
      if (c.status.toLowerCase() == 'sold') {
        soldCount++;
        soldValue += c.value;
        soldCost += c.cost;
        bucket[2] += 1;
        bucket[3] += c.value;
        bucket[4] += c.cost;
      } else {
        boughtCount++;
        boughtValue += c.value;
        boughtCost += c.cost;
        bucket[0] += 1;
        bucket[1] += c.value;
      }
    }

    return _ReloadSummary(
      boughtCount: boughtCount,
      boughtValue: boughtValue,
      boughtCost: boughtCost,
      soldCount: soldCount,
      soldValue: soldValue,
      soldCost: soldCost,
      bySupplier: bySupplier,
    );
  }
}

/// Cash and stock totals behind the cashier balance sheet.
///
/// Built from the sales, refunds, expenses, reload cards and product table for
/// the selected period, so one printed sheet covers both the drawer and the
/// shelves.
class _CashBalance {
  const _CashBalance({
    required this.cashSales,
    required this.cardSales,
    required this.salesTotal,
    required this.transactions,
    required this.cashRefunds,
    required this.expenses,
    required this.supplierPayments,
    required this.reloadPurchases,
    required this.reloadProfit,
    required this.reloadStockValue,
    required this.stockUnits,
    required this.stockValue,
    required this.stockCount,
  });

  /// Cash the till actually kept from customers: each bill's total minus the
  /// card part, i.e. after change handed back. A Rs 2,000 note on a Rs 1,500
  /// bill contributes Rs 1,500, so this figure matches a physical count.
  final double cashSales;

  /// Card takings, which never sit in the drawer.
  final double cardSales;

  final double salesTotal;
  final int transactions;

  /// Cash paid back out to customers.
  final double cashRefunds;

  /// Cash expenses recorded in the period. The expense form has no payment
  /// method, so every expense is taken out of the drawer.
  final double expenses;

  /// Cash paid to suppliers in the period (cheques excluded).
  final double supplierPayments;

  /// Cash paid to the ISP for reload value bought in the period.
  final double reloadPurchases;

  final double reloadProfit;
  final double reloadStockValue;

  /// Units and cost value of everything on the shelves right now.
  final double stockUnits;
  final double stockValue;
  final double stockCount;

  /// What the drawer should hold: cash in, less every cash payout — refunds,
  /// expenses, supplier payments and reload bought from the till.
  double get expectedCash =>
      cashSales - cashRefunds - expenses - supplierPayments - reloadPurchases;

  /// Taking plus reload margin, i.e. before expenses come out of it.
  double get takingsWithReload => salesTotal + reloadProfit;
}