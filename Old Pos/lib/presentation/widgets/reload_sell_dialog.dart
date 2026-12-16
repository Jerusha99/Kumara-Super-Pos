import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/utils/money_calculator.dart';
import '../../data/models/reload_card.dart';
import '../providers/reload_card_provider.dart';
import '../providers/settings_provider.dart';
import '../theme/app_colors.dart';

/// Details of the reload the cashier wants to put on the bill.
class ReloadSelection {
  const ReloadSelection({
    required this.batchId,
    required this.amount,
    required this.cost,
    required this.supplier,
    required this.cardNumber,
    this.note,
    this.customerPhone,
    this.customerName,
  });

  final String batchId;

  /// Reload value being charged to the customer (face amount).
  final double amount;

  /// What the shop paid for that value, allocated from the batch's weighted
  /// cost.
  final double cost;

  final String supplier;
  final String cardNumber;
  final String? note;
  final String? customerPhone;
  final String? customerName;
}

/// Quick "reload to the bill" sheet for the POS screen.
///
/// Reload only: the cashier picks the bought batch, types the Rupee amount and
/// the sheet resolves with a [ReloadSelection] that the POS adds to the bill as
/// its own line — so the reload counts in the total, amount received and
/// balance like any other item, and therefore in the day's sales too. There is
/// deliberately no card-counting section: buying physical card stock is the
/// admin's GRN side, never a till action.
///
/// The value is taken out of the chosen batch only when the bill is completed
/// (see `DatabaseService.completeSale`), which writes the same `sold` row into
/// the reload ledger the admin's "Sell Reload" action makes. The ledger rides
/// the LAN mirror — so the admin PC sees the sale within a heartbeat, and vice
/// versa. Nothing here moves product stock or changes a bill total by itself.
class ReloadSellDialog extends StatefulWidget {
  const ReloadSellDialog({
    super.key,
    required this.provider,
    this.reservedByBatch = const <String, double>{},
  });

  final ReloadCardProvider provider;

  /// Reload value that is already on the bill, keyed by batch id. This amount
  /// must be deducted from that batch's [ReloadCardProvider.remainingFor] so
  /// the cashier cannot oversell across multiple bill lines for the same batch.
  final Map<String, double> reservedByBatch;

  /// Shows the sheet. Resolves with the selection of reload to add to the bill,
  /// or null if the cashier backed out.
  static Future<ReloadSelection?> show(
    BuildContext context,
    ReloadCardProvider provider, {
    Map<String, double> reserved = const <String, double>{},
  }) =>
      showDialog<ReloadSelection>(
        context: context,
        builder: (_) => ReloadSellDialog(
          provider: provider,
          reservedByBatch: reserved,
        ),
      );

  @override
  State<ReloadSellDialog> createState() => _ReloadSellDialogState();
}

/// One line in the "Reload batch" picker.
///
/// Every network in [ReloadCardProvider.isps] always gets a line, even when it
/// has nothing left to sell. A sold-out network used to be filtered out of the
/// list entirely, so the till silently lost Airtel (or Mobitel, or Dialog) and
/// the cashier had no way to tell whether the network was gone or just empty.
/// Now it stays visible with a "no reload left" note and cannot be sold until
/// the shop buys stock for it again. Legacy batches whose supplier is not one
/// of the three networks are still listed while they hold value, so leftover
/// reload can always be sold.
class _ReloadChoice {
  const _ReloadChoice({
    required this.key,
    required this.label,
    required this.batch,
    required this.remaining,
  });

  final String key;

  /// Network (or legacy supplier) shown to the cashier.
  final String label;

  /// The batch to sell from, or null when this network has no value left.
  final ReloadCard? batch;

  /// Value left after the reloads already on the current bill.
  final double remaining;

  bool get canSell => batch != null && remaining > 0.005;
}

class _ReloadSellDialogState extends State<ReloadSellDialog> {
  /// The chosen line, held as a **key** rather than the object.
  ///
  /// The ledger is replaced wholesale every couple of seconds while this sheet
  /// is open (the LAN mirror reloads it on every sync), so a held ReloadCard
  /// instance goes stale the moment the other PC writes anything. Keeping the
  /// key and re-looking the batch up on each build means the sheet follows the
  /// fresh data instead of pointing at a row that is no longer in the list.
  String? _choiceKey;

  final _amount = TextEditingController();
  final _phone = TextEditingController();
  final _name = TextEditingController();

  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final choices = _choices();
    final firstOpen = choices.where((c) => c.canSell);
    _choiceKey = firstOpen.isNotEmpty
        ? firstOpen.first.key
        : (choices.isEmpty ? null : choices.first.key);
  }

  @override
  void dispose() {
    _amount.dispose();
    _phone.dispose();
    _name.dispose();
    super.dispose();
  }

  static double _doubleOf(TextEditingController c) =>
      MoneyCalculator.parseAmount(c.text) ?? 0;

  /// What the customer is being charged for this top-up.
  double get _total => _doubleOf(_amount);

  String get _currency =>
      context.read<SettingsProvider>().settings.currencySymbol;

  String _money(double v) => '$_currency ${v.toStringAsFixed(2)}';

  /// Every network the shop deals with (plus any legacy leftover batch), in a
  /// stable order, each with the value that is actually sellable right now.
  List<_ReloadChoice> _choices() {
    final provider = widget.provider;
    final choices = <_ReloadChoice>[];
    for (final isp in ReloadCardProvider.isps) {
      final batch = provider.openBatchFor(isp);
      choices.add(_ReloadChoice(
        key: batch == null ? 'isp:$isp' : 'batch:${batch.id}',
        label: isp,
        batch: batch,
        remaining: batch == null ? 0.0 : _remainingFor(batch),
      ));
    }
    for (final batch in provider.availableBatches) {
      if (ReloadCardProvider.ispOf(batch.supplier).isNotEmpty) continue;
      choices.add(_ReloadChoice(
        key: 'batch:${batch.id}',
        label: batch.supplier.trim().isEmpty ? 'Reload' : batch.supplier.trim(),
        batch: batch,
        remaining: _remainingFor(batch),
      ));
    }
    return choices;
  }

  /// The chosen line in the *current* list, or null if it is no longer there
  /// (bought value can vanish if the other PC's admin deletes the record).
  _ReloadChoice? _resolveChoice(List<_ReloadChoice> choices) {
    for (final c in choices) {
      if (c.key == _choiceKey) return c;
    }
    return null;
  }

  /// Remaining reload value in [batch] after subtracting what is already
  /// reserved for the current bill.
  double _remainingFor(ReloadCard batch) {
    final reserved = widget.reservedByBatch[batch.id] ?? 0;
    return widget.provider.remainingFor(batch) - reserved;
  }

  Future<void> _sell() async {
    if (_busy) return;
    // Re-resolve from the live list so a concurrent edit/sync can never make us
    // sell against stale figures.
    final choice = _resolveChoice(_choices());
    final batch = choice?.batch;
    if (batch == null || !choice!.canSell) {
      final name = choice?.label ?? 'This network';
      setState(() => _error = 'No $name reload left. Buy stock on the Reload '
          'screen first.');
      return;
    }
    final total = _total;
    if (total <= 0) {
      setState(() => _error = 'Enter the amount to reload.');
      return;
    }
    final remaining = _remainingFor(batch);
    if (total > remaining + 0.005) {
      setState(() => _error = 'Only ${_money(remaining)} is left in this batch '
          '— this sale is ${_money(total)}.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final allocatedCost =
          batch.value > 0 ? batch.cost * (total / batch.value) : 0.0;
      final selection = ReloadSelection(
        batchId: batch.id,
        amount: total,
        cost: (allocatedCost * 100).roundToDouble() / 100,
        supplier: batch.supplier,
        cardNumber: batch.cardNumber,
        note: null,
        customerPhone: _phone.text.trim().isEmpty ? null : _phone.text.trim(),
        customerName: _name.text.trim().isEmpty ? null : _name.text.trim(),
      );
      if (!mounted) return;
      Navigator.pop(context, selection);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final choices = _choices();
    // Follow the live list: keep the chosen network while it is still there,
    // and fall back to the first one with value left if it has gone.
    final sellable = choices.where((c) => c.canSell);
    final selected = _resolveChoice(choices) ??
        (sellable.isNotEmpty
            ? sellable.first
            : (choices.isEmpty ? null : choices.first));
    final remaining = selected?.remaining ?? 0.0;
    final canSell = selected?.canSell ?? false;
    final total = _total;
    final over = canSell && total > remaining + 0.005;
    final colors = context.appColors;

    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.sim_card),
          SizedBox(width: 10),
          Text('Sell Reload'),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InputDecorator(
                decoration: const InputDecoration(labelText: 'Reload network'),
                isEmpty: selected == null,
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: selected?.key,
                    hint: const Text('No reload network available'),
                    items: choices
                        .map((c) => DropdownMenuItem(
                              value: c.key,
                              child: Text(
                                '${c.label} — '
                                '${c.canSell ? '${_money(c.remaining)} left' : 'no reload left (buy stock)'}',
                              ),
                            ))
                        .toList(),
                    onChanged: _busy
                        ? null
                        : (key) => setState(() {
                              _choiceKey = key;
                              _error = null;
                            }),
                  ),
                ),
              ),
              if (selected != null && !canSell) ...[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: colors.dangerSoft,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    'No ${selected.label} reload left. Buy ${selected.label} '
                    'stock on the Reload screen, then sell it here.',
                    style: TextStyle(
                      color: colors.danger,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              // Reload only — no card-counting mode. The till sells value, the
              // admin's GRN side buys the physical cards.
              TextField(
                controller: _amount,
                autofocus: true,
                enabled: !_busy && canSell,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                onChanged: (_) => setState(() => _error = null),
                decoration: InputDecoration(
                  labelText: 'Reload amount (Rs)',
                  prefixText: '$_currency ',
                  helperText: canSell
                      ? 'Available: ${_money(remaining)}'
                      : 'Buy stock for ${selected?.label ?? 'this network'} '
                          'first.',
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _phone,
                      enabled: !_busy,
                      keyboardType: TextInputType.phone,
                      decoration: const InputDecoration(
                        labelText: 'Customer phone (optional)',
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _name,
                      enabled: !_busy,
                      decoration: const InputDecoration(
                        labelText: 'Customer name (optional)',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: over ? colors.dangerSoft : colors.successSoft,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'To collect',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                    Text(
                      _money(total),
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 20,
                        color: over ? colors.danger : colors.success,
                      ),
                    ),
                  ],
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(
                    color: colors.danger,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ElevatedButton.icon(
          onPressed: _busy || !canSell ? null : _sell,
          icon: _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.sell),
          label: Text(_busy ? 'Adding…' : 'Add to Bill'),
        ),
      ],
    );
  }
}
