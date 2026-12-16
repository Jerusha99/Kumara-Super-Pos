import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../../data/database/database_service.dart';
import '../../../data/models/supplier.dart';
import '../../../data/models/supplier_return.dart';
import '../../providers/settings_provider.dart';
import '../../providers/supplier_provider.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_tokens.dart';
import '../../theme/app_typography.dart';
import '../../widgets/custom_widgets.dart';
import 'supplier_screen.dart';

/// One screen that answers "what have we sent back to suppliers?" for the whole
/// shop — every recorded supplier return, newest first, with the value credited
/// back and the items that left the shelves.
///
/// A supplier return is the mirror image of a GRN: stock goes out, the outstanding
/// balance is credited, and (after an expiry or a damaged delivery) the goods go
/// back to the supplier. Returns now travel over the LAN mirror, so this screen
/// refreshes itself to stay current while open.
class SupplierReturnsScreen extends StatefulWidget {
  const SupplierReturnsScreen({super.key});

  @override
  State<SupplierReturnsScreen> createState() => _SupplierReturnsScreenState();
}

class _SupplierReturnsScreenState extends State<SupplierReturnsScreen> {
  final DatabaseService _db = DatabaseService();
  List<SupplierReturn> _returns = const [];
  bool _loading = true;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    // Cheap re-query: a return recorded on the other PC appears here within
    // seconds of the mirror pulling it down.
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final rows = await _db.getAllSupplierReturns();
      if (!mounted) return;
      setState(() {
        _returns = rows;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  /// Starts a new goods-returned-to-supplier: pick a supplier, then hand off to
  /// the same [SupplierReturnDialog] the Suppliers screen uses, and refresh the
  /// list once it closes.
  Future<void> _newReturn() async {
    final provider = context.read<SupplierProvider>();
    await provider.loadSuppliers();
    if (!mounted) return;

    final suppliers =
        provider.suppliers.where((s) => s.isActive).toList();
    if (suppliers.isEmpty) {
      showTopSnackBar(
        context,
        const SnackBar(
          content: Text('No suppliers yet — add one on the Suppliers screen.'),
        ),
      );
      return;
    }

    final chosen = await showModalBottomSheet<Supplier>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _SupplierPickerSheet(
        suppliers: suppliers,
        provider: provider,
      ),
    );
    if (chosen == null || !mounted) return;

    await showDialog<void>(
      context: context,
      builder: (_) => SupplierReturnDialog(supplier: chosen),
    );
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final symbol = context.watch<SettingsProvider>().settings.currencySymbol;
    final colors = context.appColors;
    final fmt = DateFormat('yyyy-MM-dd');

    final totalValue = _returns.fold<double>(0, (sum, r) => sum + r.total);
    final now = DateTime.now();
    final monthStart = DateTime(now.year, now.month, 1);
    final monthRows =
        _returns.where((r) => !r.returnDate.isBefore(monthStart)).toList();
    final monthValue = monthRows.fold<double>(0, (sum, r) => sum + r.total);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Supplier Returns'),
        elevation: 0,
        actions: [
          IconButton(
            tooltip: 'Refresh',
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
        flexibleSpace: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [Color(0xFFED8F03), Color(0xFFF6B93B)],
            ),
          ),
        ),
      ),
      body: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          children: [
            const DashboardHeroPanel(
              title: 'Returns to suppliers',
              subtitle:
                  'Credited back or exchanged for fresh stock — newest first, live',
              icon: Icons.assignment_return_outlined,
              colors: [Color(0xFFED8F03), Color(0xFFF6B93B)],
            ),
            const SizedBox(height: AppSpacing.md),
            Row(
              children: [
                _summaryTile('Returns', '${_returns.length}',
                    Icons.receipt_long, colors.warning, colors.warningSoft),
                const SizedBox(width: AppSpacing.sm),
                _summaryTile('Value returned', '$symbol ${totalValue.toStringAsFixed(2)}',
                    Icons.payments_outlined, colors.danger, colors.dangerSoft),
                const SizedBox(width: AppSpacing.sm),
                _summaryTile(
                    'This month',
                    '$symbol ${monthValue.toStringAsFixed(2)}',
                    Icons.calendar_month,
                    colors.success,
                    colors.successSoft),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            Expanded(child: _buildBody(symbol, fmt)),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _newReturn,
        icon: const Icon(Icons.assignment_return_outlined),
        label: const Text('New Return'),
      ),
    );
  }

  Widget _summaryTile(String label, String value, IconData icon, Color color,
          Color soft) =>
      Expanded(
        child: Container(
          padding: const EdgeInsets.all(AppSpacing.md),
          decoration: BoxDecoration(
            color: soft,
            borderRadius: AppRadius.cardRadius,
            border: Border.all(color: color.withValues(alpha: 0.30)),
          ),
          child: Row(
            children: [
              Icon(icon, color: color, size: 22),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(value,
                        style: context.typography.h3.copyWith(color: color),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    Text(label,
                        style: context.typography.caption,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
            ],
          ),
        ),
      );

  Widget _buildBody(String symbol, DateFormat fmt) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_returns.isEmpty) {
      return const EmptyState(
        icon: Icons.assignment_return_outlined,
        title: 'No returns yet',
        message:
            'When you send goods back to a supplier (from the Suppliers screen '
            'or after an expiry check), they will be listed here.',
      );
    }

    return ListView.builder(
      itemCount: _returns.length,
      itemBuilder: (context, index) =>
          _buildReturn(_returns[index], symbol, fmt),
    );
  }

  Widget _buildReturn(SupplierReturn r, String symbol, DateFormat fmt) {
    final colors = context.appColors;
    final itemCount = r.items.length;
    final exchangeBadge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: colors.successSoft,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: colors.success.withValues(alpha: 0.45)),
      ),
      child: Text(
        'EXCHANGE',
        style: context.typography.caption.copyWith(
          color: colors.success,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: GroceryCard(
        padding: EdgeInsets.zero,
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            leading: CircleAvatar(
              backgroundColor:
                  r.replacement ? colors.successSoft : colors.warningSoft,
              child: Icon(
                r.replacement
                    ? Icons.swap_horiz
                    : Icons.assignment_return_outlined,
                color: r.replacement ? colors.success : colors.warning,
              ),
            ),
            title: Row(
              children: [
                Expanded(
                  child: Text(
                    '$symbol ${r.total.toStringAsFixed(2)}',
                    style: context.typography.bodyStrong,
                  ),
                ),
                if (r.replacement) exchangeBadge,
              ],
            ),
            subtitle: Text(
              '${r.supplierName.isEmpty ? 'Unknown supplier' : r.supplierName}'
              '${r.returnNumber.isNotEmpty ? ' • ${r.returnNumber}' : ''}\n'
              '${fmt.format(r.returnDate)} • $itemCount '
              '${itemCount == 1 ? 'item' : 'items'}'
              '${r.reason.isNotEmpty ? ' • ${r.reason}' : ''}',
              style: context.typography.caption,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            childrenPadding:
                const EdgeInsets.fromLTRB(16, 0, 16, 12),
            children: [
              for (final item in r.items)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${_formatQty(item.quantity)} x '
                          '${item.productName}',
                          style: context.typography.body,
                        ),
                      ),
                      Text(
                        '$symbol ${item.lineTotal.toStringAsFixed(2)}',
                        style: context.typography.caption,
                      ),
                    ],
                  ),
                ),
              if (r.replacement)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Supplier took the goods back and handed fresh stock of '
                      'the same products in exchange — nothing credited.',
                      style: context.typography.caption
                          .copyWith(color: colors.success),
                    ),
                  ),
                ),
              if (r.returnedBy.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Returned by ${r.returnedBy}',
                      style: context.typography.caption
                          .copyWith(color: colors.textTertiary),
                    ),
                  ),
                ),
              if (r.notes.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      r.notes,
                      style: context.typography.caption
                          .copyWith(color: colors.textTertiary),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// Trims trailing `.0` so whole-unit counts read "3" instead of "3.0" while
  /// weighed stock still shows decimals.
  static String _formatQty(double qty) {
    if (qty == qty.roundToDouble()) return qty.toStringAsFixed(0);
    return qty.toStringAsFixed(2);
  }
}

/// Bottom sheet that lets the user pick which supplier a new return belongs to.
/// Pops the chosen [Supplier], or null if dismissed.
class _SupplierPickerSheet extends StatefulWidget {
  const _SupplierPickerSheet({
    required this.suppliers,
    required this.provider,
  });

  final List<Supplier> suppliers;
  final SupplierProvider provider;

  @override
  State<_SupplierPickerSheet> createState() => _SupplierPickerSheetState();
}

class _SupplierPickerSheetState extends State<_SupplierPickerSheet> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final symbol = context.read<SettingsProvider>().settings.currencySymbol;
    final q = _query.trim().toLowerCase();
    final list = widget.suppliers.where((s) {
      if (q.isEmpty) return true;
      return s.name.toLowerCase().contains(q) ||
          s.phone.toLowerCase().contains(q) ||
          s.contactPerson.toLowerCase().contains(q);
    }).toList();

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Return to which supplier?',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              controller: _search,
              autofocus: true,
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'Search supplier',
                border: OutlineInputBorder(),
              ),
              onChanged: (value) => setState(() => _query = value),
            ),
          ),
          Flexible(
            child: list.isEmpty
                ? const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('No matching supplier'),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: list.length,
                    itemBuilder: (context, index) {
                      final s = list[index];
                      final owes = widget.provider.outstandingFor(s.id);
                      return ListTile(
                        leading: CircleAvatar(
                          child: Text(
                            s.name.isEmpty
                                ? '?'
                                : s.name[0].toUpperCase(),
                          ),
                        ),
                        title: Text(s.name),
                        subtitle: Text(
                          s.contactPerson.isNotEmpty
                              ? s.contactPerson
                              : s.phone,
                        ),
                        trailing: owes > 0.005
                            ? Text('Owes $symbol ${owes.toStringAsFixed(2)}')
                            : const Text('Fully paid'),
                        onTap: () => Navigator.pop(context, s),
                      );
                    },
                  ),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}
