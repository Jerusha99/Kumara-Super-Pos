import 'package:uuid/uuid.dart';

class Product {
  Product({
    required this.name,
    required this.barcode,
    required this.categoryId,
    required this.buyingPrice,
    required this.sellingPrice,
    required this.quantity,
    String? id,
    this.expiryDate,
    this.supplierId,
    this.reorderLevel,
    this.imagePath,
    this.soldByWeight = false,
    this.piecesPerBox = 1,
    this.singlePrice = 0,
    DateTime? createdAt,
    DateTime? updatedAt,
    this.catalogUpdatedAt,
  })  : id = id ?? const Uuid().v4(),
        createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now();

  // Create from Map (from database)
  factory Product.fromMap(Map<String, dynamic> map) => Product(
        id: map['id'] as String,
        name: map['name'] as String,
        barcode: map['barcode'] as String,
        categoryId: map['categoryId'] as String,
        buyingPrice: (map['buyingPrice'] as num).toDouble(),
        sellingPrice: (map['sellingPrice'] as num).toDouble(),
        quantity: (map['quantity'] as num).toDouble(),
        expiryDate: map['expiryDate'] != null
            ? DateTime.parse(map['expiryDate'] as String)
            : null,
        supplierId: map['supplierId'] as String?,
        reorderLevel: map['reorderLevel'] as int?,
        imagePath: map['imagePath'] as String?,
        soldByWeight: (map['soldByWeight'] as int? ?? 0) == 1,
        piecesPerBox: (map['piecesPerBox'] as num?)?.toInt() ?? 1,
        singlePrice: (map['singlePrice'] as num?)?.toDouble() ?? 0,
        createdAt: DateTime.parse(map['createdAt'] as String),
        updatedAt: DateTime.parse(map['updatedAt'] as String),
        catalogUpdatedAt: map['catalogUpdatedAt'] == null ||
                (map['catalogUpdatedAt'] as String?)?.isEmpty == true
            ? null
            : DateTime.parse(map['catalogUpdatedAt'] as String),
      );
  final String id;
  final String name;
  final String barcode;
  final String categoryId;
  final double buyingPrice;
  final double sellingPrice;
  final double quantity;
  final DateTime? expiryDate; // For grocery products
  final String? supplierId; // Link to primary supplier
  final int? reorderLevel; // Auto-reorder when below this quantity
  final String? imagePath; // Path to product image
  /// When true the product is sold per kilogram and the POS allows
  /// fractional quantities (e.g. 0.500 kg of a weighed item). sellingPrice is
  /// per kg.
  final bool soldByWeight;
  /// Break-bulk: how many single pieces make up one box. `1` means the product
  /// is not sold loose. Stock (`quantity`) stays in boxes; a single piece sold
  /// at the counter deducts `1 / piecesPerBox` of a box.
  final int piecesPerBox;
  /// Break-bulk: the price of one single piece when sold loose from the box.
  /// `0` falls back to `sellingPrice / piecesPerBox`.
  final double singlePrice;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// When the item's *details* (photo, name, price, category, barcode) were
  /// last changed — unlike [updatedAt], which every stock movement stamps too.
  ///
  /// The two stay separate on purpose. A busy seller has its [updatedAt]
  /// bumped several times an hour by ordinary sales, so a sync stamp driven by
  /// that would either re-ship the row for ever or — worse — let a sale made a
  /// second later silence a genuine edit from another PC. Catalogue edits are
  /// compared on this stamp instead, so a new photo typed in at the office PC
  /// always reaches the host, and then every terminal after it.
  final DateTime? catalogUpdatedAt;

  /// True when this product can be sold both as a whole box and as loose
  /// single pieces (only its box carries a barcode).
  bool get isBreakBulk => piecesPerBox > 1;

  /// Price charged for one single piece sold loose from the box.
  double get loosePrice => singlePrice > 0
      ? singlePrice
      : (piecesPerBox > 1 ? sellingPrice / piecesPerBox : sellingPrice);

  /// Human-readable stock for this product. Break-bulk stock (tracked in
  /// boxes) is shown as whole boxes plus loose pieces, e.g. "2 boxes + 3
  /// pieces"; everything else is just the number, trimmed of trailing zeros.
  String stockLabel(double qty) {
    if (!isBreakBulk || qty <= 0) return _trimQty(qty);
    final n = piecesPerBox;
    var boxes = qty.floor();
    var pieces = ((qty - boxes) * n).round();
    if (pieces >= n) {
      boxes += 1;
      pieces = 0;
    }
    if (boxes > 0 && pieces > 0) {
      return '$boxes ${boxes == 1 ? 'box' : 'boxes'} + '
          '$pieces ${pieces == 1 ? 'piece' : 'pieces'}';
    }
    if (boxes > 0) return '$boxes ${boxes == 1 ? 'box' : 'boxes'}';
    return '$pieces ${pieces == 1 ? 'piece' : 'pieces'}';
  }

  static String _trimQty(double v) {
    if (v == v.roundToDouble()) return v.toInt().toString();
    return v.toStringAsFixed(3).replaceFirst(RegExp(r'\.?0+$'), '');
  }

  // Getters for profit calculation
  double get profit => sellingPrice - buyingPrice;
  double get profitMargin => (profit / sellingPrice) * 100;

  // Getters for expiry tracking
  bool get isExpired =>
      expiryDate != null && expiryDate!.isBefore(DateTime.now());
  bool get isExpiringSoon {
    if (expiryDate == null) {
      return false;
    }
    final daysUntilExpiry = expiryDate!.difference(DateTime.now()).inDays;
    return daysUntilExpiry <= 7 && daysUntilExpiry > 0;
  }

  // NEW: Getters for inventory management
  bool get needsReorder => reorderLevel != null && quantity <= reorderLevel!;
  bool get isLowStock => reorderLevel != null && quantity < (reorderLevel! * 2);

  int? get daysUntilExpiry {
    if (expiryDate == null) {
      return null;
    }
    return expiryDate!.difference(DateTime.now()).inDays;
  }

  Product copyWith({
    String? id,
    String? name,
    String? barcode,
    String? categoryId,
    double? buyingPrice,
    double? sellingPrice,
    double? quantity,
    DateTime? expiryDate,
    String? supplierId,
    int? reorderLevel,
    String? imagePath,
    bool? soldByWeight,
    int? piecesPerBox,
    double? singlePrice,
    DateTime? createdAt,
    DateTime? updatedAt,
    DateTime? catalogUpdatedAt,
  }) =>
      Product(
        id: id ?? this.id,
        name: name ?? this.name,
        barcode: barcode ?? this.barcode,
        categoryId: categoryId ?? this.categoryId,
        buyingPrice: buyingPrice ?? this.buyingPrice,
        sellingPrice: sellingPrice ?? this.sellingPrice,
        quantity: quantity ?? this.quantity,
        expiryDate: expiryDate ?? this.expiryDate,
        supplierId: supplierId ?? this.supplierId,
        reorderLevel: reorderLevel ?? this.reorderLevel,
        imagePath: imagePath ?? this.imagePath,
        soldByWeight: soldByWeight ?? this.soldByWeight,
        piecesPerBox: piecesPerBox ?? this.piecesPerBox,
        singlePrice: singlePrice ?? this.singlePrice,
        createdAt: createdAt ?? this.createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        catalogUpdatedAt: catalogUpdatedAt ?? this.catalogUpdatedAt,
      );

  // Convert to Map for database
  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'barcode': barcode,
        'categoryId': categoryId,
        'buyingPrice': buyingPrice,
        'sellingPrice': sellingPrice,
        'quantity': quantity,
        'expiryDate': expiryDate?.toIso8601String(),
        'supplierId': supplierId,
        'reorderLevel': reorderLevel,
        'imagePath': imagePath,
        'soldByWeight': soldByWeight ? 1 : 0,
        'piecesPerBox': piecesPerBox,
        'singlePrice': singlePrice,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
        'catalogUpdatedAt': catalogUpdatedAt?.toIso8601String(),
      };

  @override
  String toString() =>
      'Product(id: $id, name: $name, barcode: $barcode, quantity: $quantity)';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is Product && runtimeType == other.runtimeType && id == other.id;

  @override
  int get hashCode => id.hashCode;
}
