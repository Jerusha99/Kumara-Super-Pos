import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/database/database_service.dart';
import '../../data/models/cart_item.dart';
import '../../data/models/held_bill.dart';
import '../../data/models/product.dart';
import '../../data/models/sale.dart';
import '../../data/services/network_sync.dart';
import '../../data/services/stock_sync.dart';
import '../../data/services/supabase_sync_service.dart';

class SalesProvider extends ChangeNotifier {
  final DatabaseService _dbService = DatabaseService();

  List<CartItem> _cartItems = [];

  /// Line ids in "most recently scanned first" order. The cart itself stays in
  /// scan order (so a printed bill lists items in the order they were rung up),
  /// but the till shows [displayCartItems] so the item just scanned is always
  /// at the top where the cashier can see it.
  final List<String> _recentOrder = [];

  /// The whole-bill discount **in rupees** — not a percentage.
  ///
  /// Storing rupees is what makes the Rs mode in the discount dialog exact: a
  /// Rs 400 discount on a Rs 2,000 bill must stay Rs 400, whatever the subtotal.
  /// Percent mode converts to rupees once, at the moment it is entered, so the
  /// money the cashier agreed with the customer is what the bill actually takes
  /// off — changing the cart afterwards can never silently re-scale it.
  double _billDiscount = 0;

  double _discountPercentage = 0;
  final List<HeldBill> _heldBills = [];
  Sale? _lastSale;

  List<CartItem> get cartItems => _cartItems;

  /// Cart lines ordered newest-scan-first, for display in the POS cart list.
  /// Any line not yet tracked (for example one restored from a held bill) is
  /// appended in its natural order, so a line can never go missing.
  List<CartItem> get displayCartItems {
    if (_recentOrder.isEmpty || _cartItems.length <= 1) return _cartItems;
    final byId = {for (final item in _cartItems) item.id: item};
    final ordered = <CartItem>[];
    for (final id in _recentOrder) {
      final item = byId.remove(id);
      if (item != null) ordered.add(item);
    }
    ordered.addAll(byId.values);
    return ordered;
  }

  int get itemCount => _cartItems.length;
  double get subtotal =>
      _cartItems.fold<double>(0, (sum, item) => sum + item.subtotal);
  double get totalDiscount => _cartItems.fold<double>(
        0,
        (sum, item) => sum + item.discountAmount,
      ) +
      // A rupee discount can never exceed the subtotal, so a bill can never go
      // negative. The clamp also absorbs the rounding of a percentage entry.
      (_billDiscount > subtotal ? subtotal : _billDiscount);
  double get total => subtotal - totalDiscount;
  double get discountPercentage => _discountPercentage;
  /// The whole-bill discount in rupees, for the UI to show and re-edit.
  double get billDiscount => _billDiscount;
  List<HeldBill> get heldBills => _heldBills;
  Sale? get lastSale => _lastSale;

  /// Adds a product to the cart, resolving the price from the oldest stock
  /// batch (FIFO) so goods bought at an older price are sold at that price.
  ///
  /// [loose] adds single pieces taken from the box (a product whose only
  /// barcode is printed on the box) at the per-piece price instead of whole
  /// boxes. A box line and a loose line for the same product are kept apart in
  /// the cart.
  Future<void> addToCart(
    Product product, {
    double quantity = 1,
    bool loose = false,
  }) async {
    if (product.quantity <= 0) {
      return; // Don't add out of stock items
    }

    final ppb = product.piecesPerBox > 0 ? product.piecesPerBox : 1;
    final isLoose = loose && ppb > 1;
    final lineId = isLoose ? '${product.id}#loose' : product.id;

    final existingIndex = _cartItems.indexWhere((item) => item.id == lineId);

    // Whole boxes and single pieces are always whole: a box line can never hold
    // a fraction of a box, and a loose line can never hold a fraction of a
    // piece (stock is snapped onto piece boundaries after each sale).
    double capToWhole(double qty) =>
        product.isBreakBulk ? qty.floorToDouble() : qty;

    final double desiredQuantity;
    if (existingIndex >= 0) {
      final updated = _cartItems[existingIndex];
      // Stock left for this line, converted back to the line's selling unit.
      final maxAddable = capToWhole(isLoose
          ? (product.quantity - updated.stockQuantity) * ppb
          : product.quantity - updated.stockQuantity);
      if (maxAddable <= 0) {
        return;
      }
      final add = quantity.clamp(0.0, maxAddable);
      updated.quantity += add;
      desiredQuantity = updated.quantity;
    } else {
      final maxAddable = capToWhole(
          isLoose ? product.quantity * ppb : product.quantity);
      desiredQuantity = quantity.clamp(0.0, maxAddable);
      if (desiredQuantity <= 0) return;
      _cartItems.add(
        CartItem(
          id: lineId,
          product: product,
          quantity: desiredQuantity,
          unitPrice: isLoose ? product.loosePrice : product.sellingPrice,
          loose: isLoose,
          piecesPerBox: ppb,
        ),
      );
    }

    // Resolve the FIFO price for the whole line. When the line spans several
    // batches with different prices this is the weighted average, exactly what
    // processSale charges. A loose line keeps the per-piece price the shop set,
    // so it is not re-priced from the box batches.
    final index = _cartItems.indexWhere((i) => i.id == lineId);
    if (index >= 0 && !_cartItems[index].loose) {
      try {
        final plan =
            await _dbService.getFifoPlan(product, _cartItems[index].stockQuantity);
        _cartItems[index].unitPrice = plan.effectivePrice;
      } catch (_) {
        // Keep the current price if the plan cannot be resolved.
      }
    }

    // The line the cashier just scanned (or topped up) becomes the newest, so
    // it shows at the top of the cart without scrolling a long bill.
    _touchLine(lineId);

    notifyListeners();
  }

  /// Marks a cart line as the most recently handled one (display order only —
  /// [_cartItems] keeps its scan order for the printed bill).
  void _touchLine(String lineId) {
    _recentOrder.remove(lineId);
    _recentOrder.insert(0, lineId);
  }

  /// Adds a shopping-bag line to the bill.
  ///
  /// Two cases, decided by the caller:
  ///
  /// * A plain retail charge (Rs 3 / 5 / 10 …) — no [bagId], so it is just a
  ///   bill charge for the little bags a customer buys. No stock anywhere
  ///   moves and no usage is logged.
  /// * A bag from the Shopping Bags section — pass its real [bagId] (and its
  ///   [bagCost]) and the bundle stock is taken and logged as a `customer_sell`
  ///   inside [DatabaseService.completeSale], so bundles sold are counted
  ///   automatically.
  ///
  /// The money always shows on the bill, in reports and on the LAN mirror like
  /// any other line. The same line id reuses (tops up) its line.
  Future<void> addBagChargeToCart({
    required double price,
    double quantity = 1,
    String? label,
    String? bagId,
    double bagCost = 0,
  }) async {
    if (price <= 0 || quantity <= 0) return;
    final lineId = 'bag-charge:${bagId ?? price.toStringAsFixed(2)}';

    final index = _cartItems.indexWhere((i) => i.id == lineId);
    if (index >= 0) {
      _cartItems[index].quantity += quantity;
      _touchLine(lineId);
      notifyListeners();
      return;
    }

    final name = label ?? 'Shopping Bag (Rs ${price.toStringAsFixed(0)})';
    final stub = Product(
      name: name,
      barcode: 'BAG-${price.toStringAsFixed(0)}',
      categoryId: '',
      buyingPrice: 0,
      sellingPrice: price,
      quantity: 0,
    );
    _cartItems.add(CartItem(
      id: lineId,
      product: stub,
      quantity: quantity,
      unitPrice: price,
      isBag: true,
      bagId: bagId ?? price.toStringAsFixed(2),
      bagPrice: price,
      bagCost: bagCost,
    ));
    _touchLine(lineId);
    notifyListeners();
  }

  /// Adds a reload (phone top-up) to the current bill as its own line.
  ///
  /// The customer is charged the reload [amount] like any other item, so the
  /// bill total, amount received and balance all work as usual. The value is
  /// taken out of the reload ledger for [batchId] only when the bill is
  /// completed (see [DatabaseService.completeSale]) — so removing the line, or
  /// abandoning the bill, never leaves the reload ledger short. Nothing here
  /// touches product or shopping-bag stock.
  ///
  /// [cost] is what the shop paid for this value (allocated from the batch);
  /// it rides the line so the ledger records the true margin.
  Future<void> addReloadToCart({
    required String label,
    required String batchId,
    required double amount,
    required double cost,
    String supplier = '',
    String cardNumber = '',
    String customerName = '',
    String customerPhone = '',
    String? note,
  }) async {
    if (amount <= 0) return;
    // Each top-up is its own line (and its own ledger row on completion), so a
    // customer buying Rs 100 twice reads as two clear entries, not one Rs 200.
    final lineId = 'reload:$batchId:${DateTime.now().microsecondsSinceEpoch}';
    final stub = Product(
      name: label,
      barcode: 'RELOAD',
      categoryId: '',
      buyingPrice: cost,
      sellingPrice: amount,
      quantity: 0,
    );
    _cartItems.add(CartItem(
      id: lineId,
      product: stub,
      quantity: 1,
      unitPrice: amount,
      isReload: true,
      reloadBatchId: batchId,
      reloadCost: cost,
      reloadSupplier: supplier,
      reloadCardNumber: cardNumber,
      reloadCustomerName: customerName,
      reloadCustomerPhone: customerPhone,
      reloadNote: note,
    ));
    _touchLine(lineId);
    notifyListeners();
  }

  /// Reload value already sitting on the current bill for [batchId].
  ///
  /// The reload ledger only changes when a bill is completed, so the POS uses
  /// this to stop the same batch being oversold across several bill lines: what
  /// is already in the cart is spoken for.
  double reloadInCartFor(String batchId) => _cartItems
      .where((i) => i.isReload && i.reloadBatchId == batchId)
      .fold(0.0, (sum, i) => sum + i.unitPrice * i.quantity);

  /// Reload value already on the bill, per batch id.
  Map<String, double> get reloadReservedByBatch {
    final reserved = <String, double>{};
    for (final item in _cartItems) {
      if (!item.isReload) continue;
      reserved[item.reloadBatchId] =
          (reserved[item.reloadBatchId] ?? 0) + item.unitPrice * item.quantity;
    }
    return reserved;
  }

  void removeFromCart(String lineId) {
    _cartItems.removeWhere((item) => item.id == lineId);
    _recentOrder.remove(lineId);
    notifyListeners();
  }

  Future<void> updateCartItemQuantity(String lineId, double quantity) async {
    final index = _cartItems.indexWhere((item) => item.id == lineId);
    if (index < 0) {
      return;
    }
    if (quantity <= 0) {
      _cartItems.removeAt(index);
      _recentOrder.remove(lineId);
      notifyListeners();
      return;
    }

    final item = _cartItems[index];
    if (item.isReload) {
      // A reload line is a fixed value against a batch; the +/- keys never
      // change it (remove the line to take it off the bill).
      return;
    }
    if (item.isBag) {
      // Bag lines carry their own price and own no grocery stock, so a bundle
      // can simply be rung up as a quantity — the stock maths below, which
      // would clamp a stub product with quantity 0 down to nothing, must not
      // apply to them.
      item.quantity = quantity;
      notifyListeners();
      return;
    }
    // Stock left for this line, after what the other cart lines already hold.
    var otherStock = 0.0;
    for (final other in _cartItems) {
      if (other.id != lineId && other.product.id == item.product.id) {
        otherStock += other.stockQuantity;
      }
    }
    final stockLeft = item.product.quantity - otherStock;
    final ppb = item.piecesPerBox > 0 ? item.piecesPerBox : 1;
    final rawMax = item.loose ? stockLeft * ppb : stockLeft;
    // Break-bulk lines are always expressed in whole boxes / whole pieces.
    final maxLine = item.product.isBreakBulk ? rawMax.floorToDouble() : rawMax;
    final validQuantity =
        maxLine <= 0 ? 0.0 : quantity.clamp(0.0, maxLine);
    if (validQuantity <= 0) {
      _cartItems.removeAt(index);
      notifyListeners();
      return;
    }
    item.quantity = validQuantity;

    if (item.loose) {
      item.unitPrice = item.product.loosePrice;
    } else {
      try {
        final plan =
            await _dbService.getFifoPlan(item.product, item.stockQuantity);
        item.unitPrice = plan.effectivePrice;
      } catch (_) {
        // Keep the current price if the plan cannot be resolved.
      }
    }

    notifyListeners();
  }

  void updateCartItemDiscount(String lineId, double discount) {
    final index = _cartItems.indexWhere((item) => item.id == lineId);
    if (index >= 0) {
      _cartItems[index].discount = discount;
      notifyListeners();
    }
  }

  /// Applies a whole-bill discount of exactly [amount] rupees.
  ///
  /// The discount is kept in rupees, so what was entered is what comes off the
  /// bill. It is clamped to the subtotal only because a discount larger than
  /// the bill would make the total negative.
  void applyCustomDiscount(double amount) {
    _billDiscount = amount < 0 ? 0 : (amount > subtotal ? subtotal : amount);
    // Kept in step for anything that reads the share as a percentage.
    _discountPercentage =
        subtotal > 0 ? (_billDiscount / subtotal) * 100 : 0;
    notifyListeners();
  }

  /// Applies a whole-bill discount of [percentage] percent.
  ///
  /// Converted to rupees **once**, here, so the bill carries a fixed money
  /// amount. Previously the percentage was re-applied to a live subtotal, which
  /// meant a Rs entry could be reinterpreted as a percentage and clamp to 100%.
  void applyQuickDiscount(double percentage) {
    if (percentage <= 0) {
      setGlobalDiscount(0);
      return;
    }
    applyCustomDiscount((subtotal * percentage.clamp(0, 100)) / 100);
  }

  /// Sets the whole-bill discount as a percentage of the current subtotal.
  /// Kept for callers that already think in percent.
  void setGlobalDiscount(double percentage) {
    if (percentage <= 0) {
      _billDiscount = 0;
      _discountPercentage = 0;
      notifyListeners();
      return;
    }
    applyQuickDiscount(percentage);
  }

  void holdBill({String? customerName, String notes = ''}) {
    if (_cartItems.isEmpty) {
      return;
    }

    final heldBill = HeldBill(
      items: _cartItems.map((item) => item.copyWith()).toList(),
      discountPercentage: _discountPercentage,
      billDiscount: _billDiscount,
      customerName: customerName,
      notes: notes,
    );

    _heldBills.add(heldBill);
    clearCart();
    notifyListeners();
  }

  void resumeBill(HeldBill heldBill) {
    _cartItems = heldBill.items.map((item) => item.copyWith()).toList();
    _discountPercentage = heldBill.discountPercentage;
    // A held bill keeps the rupee amount it was parked with. Older held bills
    // (parked before this was stored) fall back to re-deriving it from the
    // percentage against the restored subtotal, so their discount still lands.
    _billDiscount = heldBill.billDiscount > 0
        ? heldBill.billDiscount
        : (subtotal * heldBill.discountPercentage) / 100;
    _billDiscount =
        _billDiscount > subtotal ? subtotal : _billDiscount;
    // Show the most recently added line of the restored bill on top.
    _recentOrder
      ..clear()
      ..addAll(_cartItems.reversed.map((item) => item.id));
    _heldBills.removeWhere((bill) => bill.id == heldBill.id);
    notifyListeners();
  }

  void removeHeldBill(String billId) {
    _heldBills.removeWhere((bill) => bill.id == billId);
    notifyListeners();
  }

  void duplicateLastBill() {
    if (_lastSale == null || _lastSale!.items.isEmpty) {
      return;
    }
    notifyListeners();
  }

  void clearCart() {
    _cartItems.clear();
    _recentOrder.clear();
    _discountPercentage = 0.0;
    _billDiscount = 0;
    notifyListeners();
  }

  Future<bool> processSale({
    required String cashierId,
    required String cashierName,
    required double amountReceived,
    required String paymentMethod,
    String notes = '',
    String customerName = '',
    String customerPhone = '',
    double cashAmount = 0,
    double cardAmount = 0,
  }) async {
    if (_cartItems.isEmpty) {
      return false;
    }

    try {
      // Resolve the picking plan for every line so the sale records accurate
      // batch prices and costs.
      final saleItems = <SaleItem>[];
      for (final item in _cartItems) {
        if (item.isBag) {
          // Shopping-bag line: charged at the bag price, costed at the bag's
          // buying price. No FIFO plan - the bag owns its own stock table.
          saleItems.add(SaleItem(
            productId: 'bag:${item.bagId}',
            productName: item.product.name,
            price: item.unitPrice,
            quantity: item.quantity,
            discount: item.discount,
            costPrice: item.bagCost,
            batchNumber: '',
            barcode: item.product.barcode,
            piecesPerBox: 1,
          ));
          continue;
        }
        if (item.isReload) {
          // Reload (top-up) line: the customer pays the reload amount, which
          // shows on the bill like any other item. No FIFO plan - the value is
          // taken out of the reload ledger by completeSale instead.
          //
          // The line's cost is booked EQUAL to its price on purpose: the real
          // margin (amount - batch cost) is booked in the reload ledger, which
          // the profit report adds as its own "Reload profit" line. Costing it
          // at the batch cost here would count that margin twice.
          saleItems.add(SaleItem(
            productId: 'reload:${item.reloadBatchId}',
            productName: item.product.name,
            price: item.unitPrice,
            quantity: item.quantity,
            discount: item.discount,
            costPrice: item.unitPrice,
            batchNumber: '',
            barcode: item.product.barcode,
            piecesPerBox: 1,
          ));
          continue;
        }
        final plan =
            await _dbService.getFifoPlan(item.product, item.stockQuantity);
        // FIFO gives the cost of a whole box; a loose line records the cost of
        // the single piece it actually took.
        final costPerUnit = item.loose && item.piecesPerBox > 0
            ? plan.weightedCost / item.piecesPerBox
            : plan.weightedCost;
        saleItems.add(SaleItem(
          productId: item.product.id,
          productName: item.product.name,
          price: item.unitPrice,
          quantity: item.quantity,
          discount: item.discount,
          costPrice: costPerUnit,
          batchNumber: plan.batchLabel,
          barcode: item.product.barcode,
          allocations: plan.allocations,
          loose: item.loose,
          piecesPerBox: item.piecesPerBox,
        ));
      }

      final sequence = await _dbService.getNextInvoiceSequence();
      final invoiceNumber = formatInvoiceNumber(sequence);

      final sale = Sale(
        cashierId: cashierId,
        cashierName: cashierName,
        invoiceNumber: invoiceNumber,
        items: saleItems,
        subtotal: subtotal,
        totalDiscount: totalDiscount,
        totalAmount: total,
        amountReceived: amountReceived,
        balance: amountReceived - total,
        paymentMethod: paymentMethod,
        notes: notes,
        customerName: customerName,
        customerPhone: customerPhone,
        cashAmount: cashAmount,
        cardAmount: cardAmount,
      );

      // Save the sale and deduct stock (FIFO) atomically.
      await _dbService.completeSale(sale, List<CartItem>.from(_cartItems));

      // Keep this bill out of the LAN stock delta: the queue below already
      // moves the server's stock, so forwarding it again would double-count.
      unawaited(StockSync.noteLocalSale(_cartItems));

      _lastSale = sale;

      // Deliver to the admin PC's server when available; otherwise it is
      // queued offline and flushed on the next connection.
      unawaited(ServerSync.instance.enqueueSale(sale.toMap()));

      // Push to the cloud so the Randil Grocery POS phone app sees it live.
      unawaited(SupabaseSyncService.instance.onSaleCompleted(sale));

      // Saving the bill already queued a full safety backup: a copy of the
      // database is written to the temp folder at once and then pushed to
      // Google Drive and GitHub in the background.

      clearCart();

      return true;
    } catch (e) {
      return false;
    }
  }

  Future<List<Sale>> getAllSales() async => _dbService.getAllSales();

  Future<Sale?> getSaleById(String id) async => _dbService.getSaleById(id);
}
