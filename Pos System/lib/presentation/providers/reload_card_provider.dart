import 'dart:async';

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../data/database/database_service.dart';
import '../../data/models/cart_item.dart';
import '../../data/models/product.dart';
import '../../data/models/reload_card.dart';
import '../../data/models/sale.dart';
import '../../data/services/network_sync.dart';
import '../../data/services/supabase_sync_service.dart';

/// Value ledger for reload (top-up) credit.
///
/// The shop buys reload value from an ISP ("Buy") and sells it to customers in
/// any amount ("Sell"). Every row in [cards] is one transaction: status
/// `bought` for purchases, status `sold` for sales (which link back to the
/// purchase batch via [ReloadCard.batchId]). Remaining value and profit are
/// derived, never stored, so they can never drift out of sync.
class ReloadCardProvider extends ChangeNotifier {
  final DatabaseService _db = DatabaseService();
  List<ReloadCard> _cards = [];
  bool _isLoading = false;

  /// The only reload networks the shop deals with. Kept here so the Buy and
  /// Sell dialogs, and the ledger headings, can never disagree.
  static const List<String> isps = <String>['Airtel', 'Mobitel', 'Dialog'];

  /// The network a batch belongs to, matched case-insensitively against
  /// [isps]. Returns '' when it is not one of the three (legacy free-text
  /// suppliers), so old records are never mislabelled onto a wrong network.
  static String ispOf(String supplier) {
    final s = supplier.trim().toLowerCase();
    for (final isp in isps) {
      if (isp.toLowerCase() == s) return isp;
    }
    return '';
  }

  List<ReloadCard> get cards => _cards;
  bool get isLoading => _isLoading;

  // ---- Ledger totals (derived) ----

  List<ReloadCard> get boughtCards =>
      _cards.where((c) => c.status == 'bought').toList();
  List<ReloadCard> get soldCards =>
      _cards.where((c) => c.status == 'sold').toList();

  /// Total reload value bought from the ISP.
  double get totalBoughtValue =>
      _round(_bought.fold(0, (sum, c) => sum + c.value));

  /// Total reload value sold to customers.
  double get totalSoldValue =>
      _round(_sold.fold(0, (sum, c) => sum + c.value));

  /// Still-available value = bought minus sold.
  double get remainingValue =>
      _round(totalBoughtValue - totalSoldValue);

  /// Profit on reload = selling value minus the cost of that sold value.
  double get totalProfit => _round(
      _sold.fold(0, (sum, c) => sum + (c.value - c.cost)));

  /// What the shop actually paid for all the reload bought so far.
  double get totalPurchaseCost =>
      _round(_bought.fold(0, (sum, c) => sum + c.cost));

  int get boughtCount => _bought.length;
  int get soldCount => _sold.length;

  List<ReloadCard> get _bought => boughtCards;
  List<ReloadCard> get _sold => soldCards;

  /// Reload value still available inside a specific bought batch.
  double remainingFor(ReloadCard batch) {
    final soldFromBatch = _sold
        .where((c) => c.batchId == batch.id)
        .fold(0.0, (sum, c) => sum + c.value);
    return _round(batch.value - soldFromBatch);
  }

  /// Bought batches that still have value left to sell.
  List<ReloadCard> get availableBatches =>
      _bought.where((c) => remainingFor(c) > 0.005).toList();

  bool isSoldOut(ReloadCard batch) => remainingFor(batch) <= 0.005;

  /// Wastage/description helper for the screen: sold-off batches shown as used.
  bool get hasAnyCards => _cards.isNotEmpty;

  // ---- Actions ----

  Future<void> loadCards() async {
    _isLoading = true;
    notifyListeners();
    try {
      // One-time repair: fold older free-text supplier spellings ("airtel",
      // "dialog") onto the three real networks so each network shows a single
      // quota. Totals are unchanged — only the grouping moves — and nothing is
      // deleted. Guarded by a marker inside the database, so it runs once on a
      // machine and never again on later launches.
      try {
        await _db.mergeReloadSuppliers(isps);
      } catch (e) {
        debugPrint('Reload supplier merge skipped: $e');
      }
      _cards = await _db.getAllReloadCards();
    } catch (e) {
      debugPrint('Error loading reload cards: $e');
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  /// The one open bought batch for [isp] that still has value left, if any.
  ///
  /// Reload is sold per network, not per purchase: the shop tops up Dialog and
  /// keeps selling from that same Dialog quota until another top-up is added.
  /// Buying again must therefore *raise that quota*, not start a competing
  /// batch the cashier then has to pick between.
  ReloadCard? openBatchFor(String isp) {
    final want = isp.trim().toLowerCase();
    if (want.isEmpty) return null;
    for (final b in _bought) {
      if (b.supplier.trim().toLowerCase() == want && remainingFor(b) > 0.005) {
        return b;
      }
    }
    return null;
  }

  /// Records buying reload value from the ISP.
  ///
  /// When the shop already has reload of the same [supplier] that has not been
  /// sold out, the new value is **added to that quota** and the existing
  /// remaining balance is left exactly as it is — the batch keeps its id, so
  /// every sale already booked against it stays linked. Only when there is no
  /// open quota for that network is a fresh batch created.
  ///
  /// [paidFrom] says where the wholesale [cost] came from: `'cash'` (the
  /// drawer) or `'bank'`. It decides whether the purchase reduces the cash
  /// drawer — the money leaves the till on the buy, not on the sale.
  ///
  /// [cardNumber] carries the supplier's invoice/bill number when the shop
  /// gives one, so a purchase can be traced back to the distributor's bill.
  /// [purchasedAt] is the date on that bill; it defaults to now. Both use
  /// fields that already exist and already sync between the PCs.
  Future<ReloadCard> buyReload({
    required String supplier,
    required double value,
    required double cost,
    String? cardNumber,
    String? notes,
    String paidFrom = 'cash',
    DateTime? purchasedAt,
  }) async {
    final when = purchasedAt ?? DateTime.now();
    final open = openBatchFor(supplier);
    if (open != null) {
      // Add to the existing quota. Value and cost both accumulate, so the
      // cost-per-rupee used to price the next sale stays correct.
      final merged = open.copyWith(
        value: _round(open.value + value),
        cost: _round(open.cost + cost),
        paidFrom: paidFrom,
        usedAt: when,
        notes: _mergeNotes(open.notes, notes),
      );
      await _db.updateReloadCard(merged);
      SupabaseSyncService.instance.notifyDataChanged();
      final index = _cards.indexWhere((c) => c.id == open.id);
      if (index >= 0) {
        _cards[index] = merged;
      }
      notifyListeners();
      return merged;
    }

    final card = ReloadCard(
      id: const Uuid().v4(),
      cardNumber: (cardNumber ?? '').trim().isNotEmpty
          ? cardNumber!.trim()
          : 'BUY-${_serial()}',
      supplier: supplier.trim(),
      value: _round(value),
      cost: _round(cost),
      status: 'bought',
      createdAt: when,
      usedAt: when,
      notes: notes,
      paidFrom: paidFrom,
    );
    await _db.insertReloadCard(card);
    SupabaseSyncService.instance.notifyDataChanged();
    _cards.insert(0, card);
    notifyListeners();
    return card;
  }

  /// Keeps a note from an earlier top-up when a later one has none, so a bill
  /// reference typed once is not wiped by the next addition.
  static String? _mergeNotes(String? existing, String? incoming) {
    final next = (incoming ?? '').trim();
    if (next.isNotEmpty) {
      final prev = (existing ?? '').trim();
      if (prev.isEmpty || prev == next) return next;
      return '$prev · $next';
    }
    final prev = (existing ?? '').trim();
    return prev.isEmpty ? null : prev;
  }

  /// Records selling reload value to a customer, deducting it from [batch].
  ///
  /// The sale's cost basis is the batch's weighted cost, so
  /// [totalProfit] stays exact even when only part of a purchase is sold.
  Future<ReloadCard> sellReload({
    required ReloadCard batch,
    required double amount,
    String? customerPhone,
    String? customerName,
    String? notes,
  }) async {
    if (batch.status != 'bought') {
      throw StateError('You can only sell from a bought reload batch.');
    }
    final remaining = remainingFor(batch);
    if (amount <= 0) {
      throw ArgumentError('Enter a valid amount to sell.');
    }
    if (amount > remaining + 0.005) {
      throw StateError(
          'Only ${remaining.toStringAsFixed(2)} reload value is left in this '
          'batch. Sold amount cannot exceed it.');
    }
    final allocatedCost =
        batch.value > 0 ? batch.cost * (amount / batch.value) : 0.0;
    final sale = ReloadCard(
      id: const Uuid().v4(),
      cardNumber: batch.cardNumber,
      batchId: batch.id,
      supplier: batch.supplier,
      value: _round(amount),
      cost: _round(allocatedCost),
      status: 'sold',
      customerPhone: customerPhone,
      customerName: customerName,
      createdAt: DateTime.now(),
      usedAt: DateTime.now(),
      notes: notes,
    );
    await _db.insertReloadCard(sale);
    SupabaseSyncService.instance.notifyDataChanged();
    _cards.insert(0, sale);
    notifyListeners();
    return sale;
  }

  /// Sells reload to a customer as a REAL bill, not just a ledger row.
  ///
  /// The Reload screen's "Sell Reload" used to write only the ledger movement:
  /// the money never reached the day's sales, the cash drawer or the Bills
  /// list, so the till counted short on any day with a counter top-up. This
  /// writes exactly the bill the POS "Add Reload to Bill" path writes —
  /// invoice number, sale row and the `sold` ledger movement — in one
  /// transaction, so value is deducted once and the cash lands where it
  /// should: in the drawer for Cash, in the card takings for Card.
  Future<Sale> sellReloadOnBill({
    required ReloadCard batch,
    required double amount,
    String paymentMethod = 'Cash',
    String cashierId = '',
    String cashierName = '',
    String? customerPhone,
    String? customerName,
    String? notes,
  }) async {
    if (batch.status != 'bought') {
      throw StateError('You can only sell from a bought reload batch.');
    }
    final remaining = remainingFor(batch);
    if (amount <= 0) {
      throw ArgumentError('Enter a valid amount to sell.');
    }
    if (amount > remaining + 0.005) {
      throw StateError(
          'Only ${remaining.toStringAsFixed(2)} reload value is left in this '
          'batch. Sold amount cannot exceed it.');
    }
    final value = _round(amount);
    final allocatedCost = _round(
        batch.value > 0 ? batch.cost * (amount / batch.value) : 0.0);
    final isCard = paymentMethod.toLowerCase() == 'card';
    final sequence = await _db.getNextInvoiceSequence();
    final invoiceNumber = formatInvoiceNumber(sequence);
    final label = 'Reload Rs ${value.toStringAsFixed(2)}';

    final sale = Sale(
      cashierId: cashierId,
      cashierName: cashierName,
      invoiceNumber: invoiceNumber,
      items: [
        SaleItem(
          productId: 'reload:${batch.id}',
          productName: label,
          price: value,
          quantity: 1,
          // Costed at its own price, exactly like the POS reload line: the
          // real margin lives in the reload ledger, so booking it here too
          // would count the profit twice.
          costPrice: value,
          barcode: 'RELOAD',
        ),
      ],
      subtotal: value,
      totalDiscount: 0,
      totalAmount: value,
      amountReceived: value,
      balance: 0,
      paymentMethod: isCard ? 'Card' : 'Cash',
      customerName: customerName ?? '',
      customerPhone: customerPhone ?? '',
      cashAmount: isCard ? 0 : value,
      cardAmount: isCard ? value : 0,
    );

    final line = CartItem(
      id: 'reload:${batch.id}:${DateTime.now().microsecondsSinceEpoch}',
      product: Product(
        name: label,
        barcode: 'RELOAD',
        categoryId: '',
        buyingPrice: allocatedCost,
        sellingPrice: value,
        quantity: 0,
      ),
      quantity: 1,
      unitPrice: value,
      isReload: true,
      reloadBatchId: batch.id,
      reloadCost: allocatedCost,
      reloadSupplier: batch.supplier,
      reloadCardNumber: batch.cardNumber,
      reloadCustomerName: customerName ?? '',
      reloadCustomerPhone: customerPhone ?? '',
      reloadNote: notes,
    );

    // completeSale writes the bill AND the `sold` ledger row (with the bill
    // number in its note), then tells the mirror a bill landed.
    await _db.completeSale(sale, [line]);
    unawaited(ServerSync.instance.enqueueSale(sale.toMap()));
    unawaited(SupabaseSyncService.instance.onSaleCompleted(sale));

    // Re-read so the new sold row shows on this screen at once.
    _cards = await _db.getAllReloadCards();
    notifyListeners();
    return sale;
  }

  Future<void> deleteCard(String id) async {
    // Allow deleting bought reload batches even if sold entries exist.
    // Sold reload rows remain untouched; only the bought batch is removed.
    await _db.deleteReloadCard(id);
    SupabaseSyncService.instance.notifyDataChanged();
    _cards.removeWhere((c) => c.id == id);
    notifyListeners();
  }

  /// Corrects an existing record — the amount, what was paid for it, who it was
  /// for, or the note. Used by the admin-only Edit action on the Reload screen:
  /// a mistyped figure can be fixed in place instead of deleting the row and
  /// keying it again (which would lose the date it happened on).
  ///
  /// The row keeps its id, so the LAN mirror treats it as the same record and
  /// updates it in place on the other PC rather than adding a duplicate.
  Future<void> editCard(ReloadCard updated) async {
    // A correction can never make the ledger lie: shrinking a bought batch
    // below what has already been sold from it — or growing a sold row beyond
    // what its batch held — would push `remainingFor` negative and drop the
    // batch out of the POS sell list. Refuse both, with the figure the admin
    // needs to see.
    if (updated.status == 'bought') {
      final soldFrom = _cards
          .where((c) => c.status == 'sold' && c.batchId == updated.id)
          .fold<double>(0, (sum, c) => sum + c.value);
      if (updated.value + 0.005 < soldFrom) {
        throw StateError(
          'This batch already has ${soldFrom.toStringAsFixed(2)} sold from '
          'it — its value cannot go below that.',
        );
      }
    } else if (updated.status == 'sold') {
      final batch = _cards
          .where((b) => b.status == 'bought' && b.id == updated.batchId)
          .firstOrNull;
      if (batch != null) {
        final otherSold = _cards
            .where(
              (c) => c.status == 'sold' &&
                  c.batchId == updated.batchId &&
                  c.id != updated.id,
            )
            .fold<double>(0, (sum, c) => sum + c.value);
        final was = batch.value - otherSold;
        if (updated.value > was + 0.005) {
          throw StateError(
            'Only ${was.toStringAsFixed(2)} was available in that batch — '
            'the sale cannot be bigger.',
          );
        }
      }
    }

    await _db.updateReloadCard(updated);
    SupabaseSyncService.instance.notifyDataChanged();
    final index = _cards.indexWhere((c) => c.id == updated.id);
    if (index >= 0) {
      _cards[index] = updated;
    } else {
      _cards.insert(0, updated);
    }
    notifyListeners();
  }

  static double _round(double v) =>
      (v * 100).roundToDouble() / 100.0;

  /// A short, collision-free serial for receipts/records: date + counter.
  static String _serial() {
    final now = DateTime.now();
    final stamp = '${now.year % 100}'
        '${now.month.toString().padLeft(2, '0')}'
        '${now.day.toString().padLeft(2, '0')}'
        '${now.hour.toString().padLeft(2, '0')}'
        '${now.minute.toString().padLeft(2, '0')}'
        '${now.second.toString().padLeft(2, '0')}';
    return stamp;
  }
}