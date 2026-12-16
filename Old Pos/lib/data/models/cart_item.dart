import 'product.dart';

class CartItem { // discount is in percentage (0-100)

  CartItem({
    required this.id,
    required this.product,
    this.quantity = 1,
    this.discount = 0.0,
    double? unitPrice,
    this.loose = false,
    this.piecesPerBox = 1,
    this.isBag = false,
    this.bagId = '',
    this.bagPrice = 0,
    this.bagCost = 0,
    this.isReload = false,
    this.reloadBatchId = '',
    this.reloadCost = 0,
    this.reloadSupplier = '',
    this.reloadCardNumber = '',
    this.reloadCustomerName = '',
    this.reloadCustomerPhone = '',
    this.reloadNote,
  }) : unitPrice = unitPrice ?? product.sellingPrice;
  final String id;
  final Product product;
  double quantity;
  double discount;

  /// True for a shopping-bag line added from the POS "Bag" picker. Bags are
  /// not grocery products: the line carries a stub product only so the bill,
  /// reports and mirror behave like any other line, while the bag's own stock
  /// lives in the separate `shopping_bags` table (see completeSale).
  final bool isBag;
  final String bagId;
  final double bagPrice;
  final double bagCost;

  /// True for a reload (phone top-up) line added from the POS "Reload" till.
  ///
  /// Like a shopping-bag line, a reload is not a grocery product: the stub
  /// [product] only exists so the bill, reports and mirror behave like any
  /// other line. No product stock moves. Instead, when the bill is completed,
  /// [DatabaseService.completeSale] writes a `sold` row into the reload ledger
  /// (see `ReloadCardProvider`) so the value is taken out of the chosen batch
  /// exactly once — the same record the admin's "Sell Reload" action makes.
  final bool isReload;

  /// The bought reload batch this value was sold from. Empty for an ordinary
  /// line.
  final String reloadBatchId;

  /// What the shop actually paid for the reload value on this line, allocated
  /// from the batch's weighted cost. It is booked in the reload ledger (and so
  /// reported as reload profit), NOT in the bill's gross profit, so the reload
  /// margin is never counted twice in the profit report.
  final double reloadCost;

  /// Supplier / serial copied from the batch for the ledger row, so the sold
  /// record still reads correctly even if the batch is later deleted.
  final String reloadSupplier;
  final String reloadCardNumber;

  /// Who the top-up was for, as typed on the reload sheet. Carried onto the
  /// ledger row so reload history shows the customer, even though the bill's
  /// own customer may be blank or someone else.
  final String reloadCustomerName;
  final String reloadCustomerPhone;

  /// Free-text note carried into the ledger row (e.g. "5 cards × Rs 100").
  final String? reloadNote;

  /// The price actually being charged for this line, resolved from the
  /// oldest (FIFO) stock batch(es) for the product. Falls back to the product's
  /// current selling price when no batch price is available. Recalculated when
  /// the quantity changes so a line spanning batches is priced as a weighted
  /// average (matching what is actually charged).
  double unitPrice;

  /// True when this line sells loose single pieces taken from the box rather
  /// than whole boxes. [quantity] then counts pieces and [unitPrice] is the
  /// price of one piece.
  final bool loose;

  /// Pieces per box, copied from the product when the line was added. Only
  /// meaningful for a [loose] line (used to work out the fraction of a box the
  /// pieces take off stock).
  final int piecesPerBox;

  /// True when this line sells whole boxes (the box carries the only barcode).
  bool get isBox => product.isBreakBulk && !loose;

  /// How much this line removes from the product's stock, expressed in the
  /// product's stock unit (boxes). A loose line takes `quantity / piecesPerBox`
  /// of a box; every other line takes its quantity box for box.
  double get stockQuantity =>
      loose && piecesPerBox > 0 ? quantity / piecesPerBox : quantity;

  double get subtotal => unitPrice * quantity;
  double get discountAmount => (subtotal * discount) / 100;
  double get total => subtotal - discountAmount;

  CartItem copyWith({
    String? id,
    Product? product,
    double? quantity,
    double? discount,
    double? unitPrice,
    bool? loose,
    int? piecesPerBox,
    bool? isBag,
    String? bagId,
    double? bagPrice,
    double? bagCost,
    bool? isReload,
    String? reloadBatchId,
    double? reloadCost,
    String? reloadSupplier,
    String? reloadCardNumber,
    String? reloadCustomerName,
    String? reloadCustomerPhone,
    String? reloadNote,
  }) => CartItem(
      id: id ?? this.id,
      product: product ?? this.product,
      quantity: quantity ?? this.quantity,
      discount: discount ?? this.discount,
      unitPrice: unitPrice ?? this.unitPrice,
      loose: loose ?? this.loose,
      piecesPerBox: piecesPerBox ?? this.piecesPerBox,
      isBag: isBag ?? this.isBag,
      bagId: bagId ?? this.bagId,
      bagPrice: bagPrice ?? this.bagPrice,
      bagCost: bagCost ?? this.bagCost,
      isReload: isReload ?? this.isReload,
      reloadBatchId: reloadBatchId ?? this.reloadBatchId,
      reloadCost: reloadCost ?? this.reloadCost,
      reloadSupplier: reloadSupplier ?? this.reloadSupplier,
      reloadCardNumber: reloadCardNumber ?? this.reloadCardNumber,
      reloadCustomerName: reloadCustomerName ?? this.reloadCustomerName,
      reloadCustomerPhone: reloadCustomerPhone ?? this.reloadCustomerPhone,
      reloadNote: reloadNote ?? this.reloadNote,
    );

  @override
  String toString() =>
      'CartItem(id: $id, product: ${product.name}, quantity: $quantity, total: $total)';
}
