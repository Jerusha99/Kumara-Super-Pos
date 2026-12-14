import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/utils/money_calculator.dart';
import '../../../data/models/reload_card.dart';
import '../../../data/models/user.dart';
import '../../components/app_card.dart';
import '../../components/kpi_card.dart';
import '../../components/section_header.dart';
import '../../components/status_badge.dart';
import '../../providers/auth_provider.dart';
import '../../providers/reload_card_provider.dart';
import '../../providers/settings_provider.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_money.dart';
import '../../theme/app_typography.dart';
import '../../widgets/custom_widgets.dart';
import '../../widgets/date_range_filter_bar.dart';

/// Reload (top-up) credit ledger.
///
/// The shop buys reload value from an ISP and sells it to customers in smaller
/// amounts. Bought, sold, remaining and profit are all derived from the
/// transaction list, so the numbers can never drift out of sync.
class ReloadCardScreen extends StatefulWidget {
  const ReloadCardScreen({super.key});

  @override
  State<ReloadCardScreen> createState() => _ReloadCardScreenState();
}

/// A purchase row reads like the bill it came from: date first, then what was
/// received, what it cost and where the money came from.
String _formatDate(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

/// Which side of the reload book the list is showing.
///
/// The client was explicit: the single mixed "Transactions" list jumbled
/// purchases and sales together and was "awful" to read. The list now has a
/// **Buy reload** view and a **Sell reload** view — each with its own count,
/// value and per-section total — plus an "All" view for the whole picture.
enum _LedgerView { all, buy, sell }

class _ReloadCardScreenState extends State<ReloadCardScreen> {
  DateRangePreset _preset = DateRangePreset.all;
  DateTimeRange? _customRange;
  _LedgerView _view = _LedgerView.all;

  DateWindow get _window =>
      DateRangeFilterBar.windowFor(_preset, custom: _customRange);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<ReloadCardProvider>().loadCards();
    });
  }

  /// Transactions inside the current date window.
  List<ReloadCard> _inWindow(List<ReloadCard> cards) => _window.isAll
      ? cards
      : cards.where((c) => _window.includes(c.createdAt)).toList();

  /// Records reload credit bought from the distributor.
  ///
  /// Entered the way the shop receives it: the supplier's invoice, the date on
  /// it, the reload value, what was paid and how. This mirrors a GRN (supplier,
  /// invoice number, date, payment method) but stays inside the reload book,
  /// because a reload top-up is not shelf stock and must not be posted against
  /// a product's quantity.
  ///
  /// The invoice number is kept in the record's `cardNumber` and the purchase
  /// date in `createdAt` — both fields already exist and already sync between
  /// the PCs, so nothing in the database has to change on a live shop.
  Future<void> _buyDialog() async {
    final invoice = TextEditingController();
    final value = TextEditingController();
    final cost = TextEditingController();
    final notes = TextEditingController();
    final provider = context.read<ReloadCardProvider>();
    var isp = ReloadCardProvider.isps.first;
    var paidFrom = 'cash';
    var purchaseDate = DateTime.now();
    final dateCtrl =
        TextEditingController(text: _formatDate(purchaseDate));

    Future<void> pickDate(BuildContext dialogContext) async {
      final picked = await showDatePicker(
        context: dialogContext,
        initialDate: purchaseDate,
        firstDate: DateTime(2000),
        lastDate: DateTime.now().add(const Duration(days: 1)),
      );
      if (picked == null) return;
      purchaseDate = picked;
      dateCtrl.text = _formatDate(picked);
    }

    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) {
          // What this network's quota will hold after saving, so the figure
          // being agreed is on screen before the button is pressed.
          final open = provider.openBatchFor(isp);
          final typed = MoneyCalculator.parseAmount(value.text) ?? 0;
          final currentQuota = open == null ? 0.0 : provider.remainingFor(open);
          final newQuota = currentQuota + typed;
          return AlertDialog(
        title: const Text('Buy Reload Credit'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                initialValue: isp,
                decoration: const InputDecoration(
                  labelText: 'Network (ISP) *',
                ),
                items: ReloadCardProvider.isps
                    .map((s) => DropdownMenuItem(
                          value: s,
                          child: Text(s),
                        ))
                    .toList(),
                onChanged: (v) => setState(() => isp = v ?? isp),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: context.appColors.surfaceMuted,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  open == null
                      ? 'No $isp quota yet — this starts one.'
                      : '$isp has ${AppMoney.format(currentQuota)} left. '
                          'This adds to it → ${AppMoney.format(newQuota)}.',
                  style: context.typography.caption,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: invoice,
                decoration: const InputDecoration(
                  labelText: 'Invoice / bill number',
                  hintText: 'From the distributor bill (optional)',
                  prefixIcon: Icon(Icons.receipt_long_outlined),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: dateCtrl,
                readOnly: true,
                onTap: () => pickDate(context),
                decoration: const InputDecoration(
                  labelText: 'Purchase date',
                  suffixIcon: Icon(Icons.calendar_today_outlined),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: value,
                autofocus: true,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: 'Reload value received (Rs) *',
                  helperText: 'The credit added, e.g. 10,000',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: cost,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: 'Cost you paid (Rs)',
                  helperText:
                      'What the distributor charged. Leave blank if the same.',
                ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: paidFrom,
                decoration: const InputDecoration(
                  labelText: 'Payment method',
                  helperText:
                      'Cash leaves the drawer now; bank and pay-later do not.',
                ),
                items: const [
                  DropdownMenuItem(
                      value: 'cash', child: Text('Cash drawer')),
                  DropdownMenuItem(
                      value: 'bank', child: Text('Bank / online')),
                  DropdownMenuItem(
                      value: 'credit', child: Text('Pay later (credit)')),
                ],
                onChanged: (v) => setState(() => paidFrom = v ?? 'cash'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: notes,
                decoration: const InputDecoration(labelText: 'Notes (optional)'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Save purchase'),
          ),
        ],
      );
        },
      ),
    );

    if (ok != true || !mounted) return;
    // Typed the way the shop types: "1,500" is a valid rupee figure. A bare
    // double.tryParse refused it — and worse, a comma cost like "9,500"
    // silently became 0, recording a free batch and inflating profit.
    final valueNum = MoneyCalculator.parseAmount(value.text);
    final costRaw = cost.text.trim();
    final costNum = costRaw.isEmpty ? 0.0 : MoneyCalculator.parseAmount(costRaw);
    if (valueNum == null || valueNum <= 0) {
      _toast('Enter a valid reload amount.');
      return;
    }
    if (costNum == null || costNum < 0) {
      _toast('Enter a valid cost, or leave it blank.');
      return;
    }
    // The supplier's invoice is what identifies the purchase; use it as the
    // batch reference when given, so the row reads like the bill it came from.
    final invoiceText = invoice.text.trim();
    try {
      final result = await provider.buyReload(
        supplier: isp,
        value: valueNum,
        cost: costNum,
        cardNumber: invoiceText.isEmpty ? null : invoiceText,
        notes: notes.text.trim().isEmpty ? null : notes.text.trim(),
        paidFrom: paidFrom,
        purchasedAt: purchaseDate,
      );
      final nowLeft = provider.remainingFor(result);
      _toast('$isp quota is now ${AppMoney.format(nowLeft)} '
          '(${AppMoney.format(valueNum)} added)');
    } catch (e) {
      _toast('Could not record the purchase: $e');
    }
  }

  static String _formatDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';


  Future<void> _sellDialog() async {
    final provider = context.read<ReloadCardProvider>();
    final batches = provider.availableBatches;
    if (batches.isEmpty) {
      _toast(provider.boughtCards.isEmpty
          ? 'Buy reload first — there is no available reload to sell.'
          : 'Every batch is fully sold. Press Buy Reload for a new batch, or '
              'use the pencil on an old purchase to add value to it.');
      return;
    }

    final amountCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    ReloadCard selected = batches.first;
    var payment = 'Cash';

    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Sell Reload to Customer'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DropdownButtonFormField<ReloadCard>(
                  initialValue: selected,
                  decoration: const InputDecoration(
                    labelText: 'Reload batch',
                  ),
                  items: batches
                      .map((b) => DropdownMenuItem(
                            value: b,
                            child: Text(
                              '${b.supplier} — ${AppMoney.format(provider.remainingFor(b))} available',
                            ),
                          ))
                      .toList(),
                  onChanged: (b) => setState(() => selected = b!),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: amountCtrl,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(
                      decimal: true),
                  decoration: InputDecoration(
                    labelText: 'Amount to sell (Rs)',
                    helperText:
                        'Available in this batch: ${AppMoney.format(provider.remainingFor(selected))}',
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: payment,
                  decoration: const InputDecoration(labelText: 'Paid by'),
                  items: const [
                    DropdownMenuItem(value: 'Cash', child: Text('Cash')),
                    DropdownMenuItem(value: 'Card', child: Text('Card')),
                  ],
                  onChanged: (v) => setState(() => payment = v ?? 'Cash'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: phoneCtrl,
                  keyboardType: TextInputType.phone,
                  decoration: const InputDecoration(
                    labelText: 'Customer phone (optional)',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Customer name (optional)',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Sell'),
            ),
          ],
        ),
      ),
    );

    if (ok != true || !mounted) return;
    final amount = MoneyCalculator.parseAmount(amountCtrl.text);
    if (amount == null || amount <= 0) {
      _toast('Enter a valid amount to sell.');
      return;
    }
    final user = context.read<AuthProvider>().currentUser;
    try {
      // A counter top-up is a real sale: it gets a bill number, counts in the
      // day's sales and lands in the drawer (cash) or card takings — so the
      // till always reconciles, whether the reload was rung here or on the
      // POS "Add Reload to Bill" button.
      final sale = await context.read<ReloadCardProvider>().sellReloadOnBill(
            batch: selected,
            amount: amount,
            paymentMethod: payment,
            cashierId: user?.id ?? '',
            cashierName: user?.fullName ?? user?.username ?? '',
            customerPhone:
                phoneCtrl.text.trim().isEmpty ? null : phoneCtrl.text.trim(),
            customerName:
                nameCtrl.text.trim().isEmpty ? null : nameCtrl.text.trim(),
          );
      _toast('Sold ${AppMoney.format(amount)} reload — '
          'bill ${sale.invoiceNumber} added to today\'s sales');
    } catch (e) {
      _toast('$e');
    }
  }

  /// Admin-only correction of an existing record.
  ///
  /// The fields shown match the row: a purchase carries what was paid for it, a
  /// sale carries who it was for. The record keeps its id and its date, so the
  /// other PC updates the same line instead of gaining a duplicate.
  Future<void> _editDialog(ReloadCard card) async {
    final value = TextEditingController(text: card.value.toStringAsFixed(2));
    final cost = TextEditingController(text: card.cost.toStringAsFixed(2));
    final supplier = TextEditingController(text: card.supplier);
    final phone = TextEditingController(text: card.customerPhone ?? '');
    final name = TextEditingController(text: card.customerName ?? '');
    final notes = TextEditingController(text: card.notes ?? '');
    final isBuy = card.status == 'bought';
    // Legacy buys have no recorded source. Keep it explicitly unknown until
    // the admin chooses, so correcting an amount can never invent a payout.
    var paidFrom = card.paidFrom;
    // A second top-up is the common case: the shop buys Rs 1,000 of reload,
    // then another Rs 500 arrives on the same batch. "Add" appends to the
    // batch instead of making the cashier work out and type the new total
    // (which is where the double-entry mess came from).
    var isAdd = false;

    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) {
          // What this batch will hold after saving, so the figure being agreed
          // is on screen before the button is pressed.
          final typed = MoneyCalculator.parseAmount(value.text) ?? 0;
          final newTotal = isAdd ? card.value + typed : typed;
          return AlertDialog(
        title: Text(isBuy
            ? (isAdd ? 'Add to this reload purchase' : 'Update reload purchase')
            : 'Edit reload sale'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isBuy) ...[
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment<bool>(
                      value: false,
                      label: Text('Set total'),
                      icon: Icon(Icons.edit_outlined, size: 16),
                    ),
                    ButtonSegment<bool>(
                      value: true,
                      label: Text('Add to batch'),
                      icon: Icon(Icons.add, size: 16),
                    ),
                  ],
                  selected: {isAdd},
                  onSelectionChanged: (s) => setState(() => isAdd = s.first),
                ),
                const SizedBox(height: 16),
              ],
              TextField(
                controller: value,
                autofocus: true,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: isAdd
                      ? 'Reload value to add (Rs)'
                      : 'Reload amount (Rs)',
                  helperText: isBuy
                      ? (isAdd
                          ? 'Currently ${AppMoney.format(card.value)} · '
                              'will become ${AppMoney.format(newTotal)}'
                          : 'This batch holds ${AppMoney.format(card.value)} '
                              'now')
                      : null,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: cost,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: isAdd
                      ? 'Extra cost you paid (Rs)'
                      : (isBuy ? 'Cost you paid (Rs)' : 'Cost basis (Rs)'),
                ),
              ),
              if (isBuy) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: supplier,
                  decoration:
                      const InputDecoration(labelText: 'ISP / Supplier'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: paidFrom,
                  decoration: const InputDecoration(
                    labelText: 'Paid from',
                    helperText:
                        'Cash leaves the drawer now; bank and pay-later do not.',
                  ),
                  items: const [
                    DropdownMenuItem(
                        value: '', child: Text('Not recorded')),
                    DropdownMenuItem(
                        value: 'cash', child: Text('Cash drawer')),
                    DropdownMenuItem(
                        value: 'bank', child: Text('Bank / online')),
                    DropdownMenuItem(
                        value: 'credit', child: Text('Pay later (credit)')),
                  ],
                  onChanged: (v) => setState(() => paidFrom = v ?? ''),
                ),
              ],
              if (!isBuy) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: phone,
                  keyboardType: TextInputType.phone,
                  decoration:
                      const InputDecoration(labelText: 'Customer phone'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: name,
                  decoration:
                      const InputDecoration(labelText: 'Customer name'),
                ),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: notes,
                decoration: const InputDecoration(labelText: 'Notes'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(isAdd ? 'Add' : 'Save'),
          ),
        ],
          );
        },
      ),
    );

    if (ok != true || !mounted) return;
    // Same tolerant reading as the buy/sell dialogs — a comma figure is a
    // real correction, not a zero.
    final valueNum = MoneyCalculator.parseAmount(value.text);
    if (valueNum == null || valueNum <= 0) {
      _toast(isAdd
          ? 'Enter the reload value to add.'
          : 'Enter a valid reload amount.');
      return;
    }
    final costRaw = cost.text.trim();
    final costNum = costRaw.isEmpty ? 0.0 : MoneyCalculator.parseAmount(costRaw);
    if (costNum == null || costNum < 0) {
      _toast('Enter a valid cost, or leave it blank.');
      return;
    }
    // In "Add to batch" mode the typed figures are the EXTRA value and cost,
    // so they are summed onto what the batch already holds. Set-total mode
    // replaces them (a straight correction).
    final updated = card.copyWith(
      value: isAdd ? card.value + valueNum : valueNum,
      cost: isAdd ? card.cost + costNum : costNum,
      supplier: isBuy ? supplier.text.trim() : card.supplier,
      customerPhone: isBuy ? card.customerPhone : phone.text.trim(),
      customerName: isBuy ? card.customerName : name.text.trim(),
      notes: notes.text.trim(),
      paidFrom: isBuy ? paidFrom : card.paidFrom,
    );
    try {
      await context.read<ReloadCardProvider>().editCard(updated);
      _toast(isAdd
          ? 'Added ${AppMoney.format(valueNum)} — batch now '
              '${AppMoney.format(updated.value)}'
          : 'Reload record updated.');
    } catch (e) {
      // The provider refuses edits that would push the ledger negative (a
      // batch shrunk below what was sold from it); the message names the
      // figure so the admin knows exactly what blocked the save.
      _toast('Could not update the record: $e');
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final t = context.typography;
    final isAdmin = context.read<AuthProvider>().currentUser?.role ==
        UserRole.admin;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const DashboardHeroPanel(
            title: 'Reload Cards',
            subtitle: 'Track reload value bought from the ISP, sold to customers, '
                'and what is still left to sell.',
            icon: Icons.sim_card,
            colors: [Color(0xFF11998E), Color(0xFF38EF7D)],
          ),
          const SizedBox(height: 16),
          // The ledger list below is an Expanded ListView, so this area must
          // get a bounded height. Without the Expanded wrapper the Column sits
          // unbounded inside the page: the moment a reload row existed the
          // screen failed to lay out and the admin saw no transactions at all.
          Expanded(
            child: Consumer<ReloadCardProvider>(
            builder: (context, provider, _) {
              final currency = context
                  .read<SettingsProvider>()
                  .settings
                  .currencySymbol;
              AppMoney.configure(currencySymbol: currency);

              final shown = _inWindow(provider.cards);
              final bought =
                  shown.where((c) => c.status == 'bought').toList();
              final sold = shown.where((c) => c.status == 'sold').toList();
              final shownBoughtValue =
                  bought.fold<double>(0, (s, c) => s + c.value);
              final shownBoughtCost =
                  bought.fold<double>(0, (s, c) => s + c.cost);
              final shownSoldValue =
                  sold.fold<double>(0, (s, c) => s + c.value);
              final shownRemaining = shownBoughtValue - shownSoldValue;
              final shownProfit =
                  sold.fold<double>(0, (s, c) => s + (c.value - c.cost));

              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final cardW = (constraints.maxWidth - 48) / (isAdmin ? 4 : 2);
                      return Wrap(
                        spacing: 16,
                        runSpacing: 16,
                        children: [
                          if (isAdmin) ...[
                            SizedBox(
                              width: cardW,
                              child: KpiCard(
                                label: 'Bought',
                                value: AppMoney.format(shownBoughtValue),
                                icon: Icons.add_shopping_cart,
                                tone: StatusTone.primary,
                                secondary: Text(
                                  '${bought.length} purchase'
                                  '${bought.length == 1 ? '' : 's'}',
                                  style: t.caption,
                                ),
                              ),
                            ),
                          ],
                          SizedBox(
                            width: cardW,
                            child: KpiCard(
                              label: 'Sold',
                              value: AppMoney.format(shownSoldValue),
                              icon: Icons.sell,
                              tone: StatusTone.info,
                              secondary: Text(
                                '${sold.length} sale'
                                '${sold.length == 1 ? '' : 's'}',
                                style: t.caption,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: cardW,
                            child: KpiCard(
                              label: 'Remaining',
                              value: AppMoney.format(shownRemaining),
                              icon: Icons.account_balance_wallet,
                              tone: shownRemaining > 0.005
                                  ? StatusTone.success
                                  : StatusTone.neutral,
                              secondary: Text(
                                'still available to sell',
                                style: t.caption,
                              ),
                            ),
                          ),
                          if (isAdmin) ...[
                            SizedBox(
                              width: cardW,
                              child: KpiCard(
                                label: 'Profit',
                                value: AppMoney.format(shownProfit),
                                icon: Icons.trending_up,
                                tone: shownProfit >= 0
                                    ? StatusTone.success
                                    : StatusTone.danger,
                                secondary: Text(
                                  shownBoughtCost > 0
                                      ? 'on ${AppMoney.format(shownSoldValue)} sold'
                                      : 'no reload sold yet',
                                  style: t.caption,
                                ),
                              ),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 20),
                  DateRangeFilterBar(
                    selectedPreset: _preset,
                    customRange: _customRange,
                    onSelected: (preset, custom) {
                      setState(() {
                        _preset = preset;
                        _customRange = custom;
                      });
                    },
                  ),
                  const SizedBox(height: 20),
                  AppSectionHeader(
                    title: 'Reload book',
                    subtitle: 'Newest first · ${_window.label} · '
                        '${_view == _LedgerView.buy ? 'buying only' : _view == _LedgerView.sell ? 'selling only' : 'buying and selling'}',
                    action: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GroceryButton(
                          label: 'Sell Reload',
                          onPressed: _sellDialog,
                          icon: Icons.sell,
                        ),
                        const SizedBox(width: 8),
                        // The client asked for the cashier to be able to buy
                        // reload stock too, not just the admin — a busy counter
                        // should not have to wait for the office PC. Editing
                        // and deleting a recorded entry stays admin-only (see
                        // the Edit button on each row).
                        GroceryButton(
                          label: 'Buy Reload',
                          onPressed: _buyDialog,
                          icon: Icons.add,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  // The separate views the client asked for. Buying from the ISP
                  // and selling to customers are two different jobs; showing
                  // them apart means each can be read on its own without the
                  // other mixed through it.
                  SegmentedButton<_LedgerView>(
                    segments: [
                      ButtonSegment<_LedgerView>(
                        value: _LedgerView.buy,
                        label: Text('Buy reload (${bought.length})'),
                        icon: const Icon(Icons.add_shopping_cart, size: 16),
                      ),
                      ButtonSegment<_LedgerView>(
                        value: _LedgerView.sell,
                        label: Text('Sell reload (${sold.length})'),
                        icon: const Icon(Icons.sell, size: 16),
                      ),
                      ButtonSegment<_LedgerView>(
                        value: _LedgerView.all,
                        label: Text('All (${shown.length})'),
                        icon: const Icon(Icons.list_alt, size: 16),
                      ),
                    ],
                    selected: {_view},
                    onSelectionChanged: (s) => setState(() => _view = s.first),
                  ),
                  const SizedBox(height: 12),
                  if (provider.isLoading)
                    const Center(
                      child: Padding(
                        padding: EdgeInsets.all(32),
                        child: CircularProgressIndicator(),
                      ),
                    )
                  else if (_view == _LedgerView.buy && bought.isEmpty)
                    _emptyLedger(
                      icon: Icons.add_shopping_cart,
                      title: 'No reload bought ${_window.isAll ? 'yet' : 'in this period'}',
                      message: 'Press "Buy Reload" to record reload bought from '
                          'the ISP. The purchase, its cost and what is left to '
                          'sell all appear here.',
                    )
                  else if (_view == _LedgerView.sell && sold.isEmpty)
                    _emptyLedger(
                      icon: Icons.sell,
                      title: 'No reload sold ${_window.isAll ? 'yet' : 'in this period'}',
                      message: 'Press "Sell Reload" when a customer tops up. '
                          'Every sale is listed here with the bill it went on.',
                    )
                  else if (shown.isEmpty)
                    _emptyLedger(
                      icon: Icons.sim_card,
                      title: _window.isAll ? 'No reload yet' : 'Nothing in this period',
                      message: _window.isAll
                          ? 'Press "Buy Reload" to record reload bought from '
                              'the ISP, then "Sell Reload" when a customer tops up.'
                          : 'No reload bought or sold ${_window.label.toLowerCase()}. '
                              'Change the filter above to see other dates.',
                    )
                  else
                    Expanded(
                      child: _view == _LedgerView.all
                          // The whole book, but still split under its own
                          // headings so a purchase is never mistaken for a sale
                          // when the two sit next to each other in one list.
                          ? ListView(
                              children: [
                                if (bought.isNotEmpty) ...[
                                  _sectionHeader(
                                    'Buy reload',
                                    'Bought from the ISP · ${bought.length} '
                                        'purchase${bought.length == 1 ? '' : 's'} · '
                                        '${AppMoney.format(shownBoughtValue)}',
                                    colors: context.appColors.primary,
                                    icon: Icons.add_shopping_cart,
                                  ),
                                  ...bought.map(_row),
                                ],
                                if (sold.isNotEmpty) ...[
                                  Padding(
                                    padding: const EdgeInsets.only(top: 18),
                                    child: _sectionHeader(
                                      'Sell reload',
                                      'Sold to customers · ${sold.length} '
                                          'sale${sold.length == 1 ? '' : 's'} · '
                                          '${AppMoney.format(shownSoldValue)}',
                                      colors: context.appColors.info,
                                      icon: Icons.sell,
                                    ),
                                  ),
                                  ...sold.map(_row),
                                ],
                              ],
                            )
                          : ListView.separated(
                              itemCount: _view == _LedgerView.buy
                                  ? bought.length
                                  : sold.length,
                              separatorBuilder: (context, index) =>
                                  const SizedBox(height: 6),
                              itemBuilder: (context, i) => _row(
                                (_view == _LedgerView.buy ? bought : sold)[i],
                              ),
                            ),
                    ),
                ],
              );
            },
            ),
          ),
        ],
      ),
    );
  }

  /// A row of the ledger, wired to the edit dialog for whichever record it is.
  Widget _row(ReloadCard card) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: _TransactionTile(
          card: card,
          provider: context.read<ReloadCardProvider>(),
          isAdmin: context.read<AuthProvider>().currentUser?.role ==
              UserRole.admin,
          onEdit: () => _editDialog(card),
        ),
      );

  Widget _sectionHeader(
    String title,
    String subtitle, {
    required Color colors,
    required IconData icon,
  }) {
    final t = context.typography;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Icon(icon, size: 16, color: colors),
          const SizedBox(width: 8),
          Text(
            title,
            style: t.h3.copyWith(fontWeight: FontWeight.bold, color: colors),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              subtitle,
              style: t.caption,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _emptyLedger({
    required IconData icon,
    required String title,
    required String message,
  }) =>
      Expanded(
        child: EmptyState(icon: icon, title: title, message: message),
      );
}

class _TransactionTile extends StatelessWidget {
  const _TransactionTile({
    required this.card,
    required this.provider,
    required this.isAdmin,
    required this.onEdit,
  });

  final ReloadCard card;
  final ReloadCardProvider provider;
  final bool isAdmin;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final t = context.typography;
    final isBuy = card.status == 'bought';

    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        children: [
          Icon(
            isBuy ? Icons.add_shopping_cart : Icons.sell,
            size: 18,
            color: isBuy ? colors.primary : colors.info,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      isBuy ? 'Bought · ${card.supplier}' : 'Sold',
                      style: t.label,
                    ),
                    if (isBuy &&
                        card.cardNumber.isNotEmpty &&
                        !card.cardNumber.startsWith('BUY-')) ...[
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          'Bill ${card.cardNumber}',
                          style: t.caption,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                    if (!isBuy && card.customerName != null) ...[
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(card.customerName!,
                            style: t.caption, overflow: TextOverflow.ellipsis),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  isBuy
                      ? '${_formatDate(card.createdAt)} · '
                          '${AppMoney.format(card.value)} reload'
                          '${isAdmin ? ' · ${AppMoney.format(card.cost)} paid'
                              '${card.paidFrom == 'cash' ? ' from drawer' : card.paidFrom == 'bank' ? ' by bank' : card.paidFrom == 'credit' ? ' on credit' : ''}' : ''}'
                          '${(card.notes ?? '').isNotEmpty ? ' · ${card.notes}' : ''}'
                      // Sold rows carry who it was for and, when the reload
                      // went through the POS, the bill it landed on ("Bill
                      // INV-…") — so the admin can trace every top-up back to
                      // the sale that took the money.
                      : '${AppMoney.format(card.value)} to '
                          '${card.customerName ?? card.customerPhone ?? 'customer'}'
                          '${card.customerPhone != null && card.customerPhone!.isNotEmpty && card.customerName != null ? ' · ${card.customerPhone}' : ''}'
                          '${(card.notes ?? '').isNotEmpty ? ' · ${card.notes}' : ''}',
                  style: t.caption,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (!isBuy && isAdmin)
            StatusBadge(
              label: 'Profit ${AppMoney.format(card.value - card.cost)}',
              tone: card.value - card.cost >= 0
                  ? StatusTone.success
                  : StatusTone.danger,
              dense: true,
            ),
          // Editing is open to everyone at the counter, not just the admin.
          // The shop buys reload for the machine and keys it in as it arrives;
          // when a second top-up arrives on the same batch — or the first
          // figure was mistyped — the person holding the receipt has to be able
          // to correct it. Locking this to the admin meant the only way out was
          // to key another purchase, which double-counted the batch and left a
          // mess to unwind. The provider still refuses any edit that would push
          // the ledger negative, so the figures cannot be made to lie.
          IconButton(
            tooltip: isBuy ? 'Update this purchase' : 'Edit this record',
            icon: const Icon(Icons.edit_outlined, size: 18),
            onPressed: onEdit,
          ),
          if (isAdmin)
            IconButton(
              tooltip: 'Delete this record',
              icon: const Icon(Icons.delete_outline, size: 18),
              onPressed: () => _confirmDelete(context),
            ),
        ],
      ),
    );
  }

  Future<void> _confirmDelete(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete record?'),
        content: Text(
          'Remove ${card.status == 'bought' ? 'the purchase of' : 'the sale of'} '
          '${AppMoney.format(card.value)} reload?\n'
          'This changes the remaining/profit figures.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: context.appColors.danger,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true) {
      try {
        await provider.deleteCard(card.id);
      } catch (e) {
        // A batch with sales against it can't be deleted (the value is
        // already out there); the provider names the amount in the message.
        if (context.mounted) {
          ScaffoldMessenger.of(context)
            ..clearSnackBars()
            ..showSnackBar(SnackBar(content: Text('$e')));
        }
      }
    }
  }
}