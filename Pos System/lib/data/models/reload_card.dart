class ReloadCard {
  final String id;
  final String cardNumber;
  final String supplier;
  final double value;
  final double cost;
  final String status; // 'bought' | 'sold' (+ legacy 'sent'/'used')
  final String? customerPhone;
  final String? customerName;
  final DateTime createdAt;
  final DateTime usedAt;
  final String? notes;

  /// For a Sold row, the id of the Bought batch it was sold from. Empty for
  /// rows that were never linked (legacy data or a plain buy).
  final String batchId;

  /// For a Bought row: where the wholesale [cost] was paid from — `'cash'`
  /// (the shop's drawer, so the drawer must come down) or `'bank'` (never
  /// touches the till). Empty on sold rows and on legacy buys whose source is
  /// unknown; unknown is never subtracted, so old data can't invent a payout.
  final String paidFrom;

  ReloadCard({
    required this.id,
    this.cardNumber = '',
    this.supplier = '',
    required this.value,
    this.cost = 0.0,
    required this.status,
    this.customerPhone,
    this.customerName,
    required this.createdAt,
    DateTime? usedAt,
    this.notes,
    this.batchId = '',
    this.paidFrom = '',
  })  : usedAt = usedAt ?? createdAt;

  Map<String, dynamic> toMap() => {
        'id': id,
        'cardNumber': cardNumber,
        'batchId': batchId,
        'supplier': supplier,
        'value': value,
        'cost': cost,
        'status': status,
        'customerPhone': customerPhone ?? '',
        'customerName': customerName ?? '',
        'createdAt': createdAt.toIso8601String(),
        'usedAt': usedAt.toIso8601String(),
        'notes': notes ?? '',
        'paidFrom': paidFrom,
      };

  factory ReloadCard.fromMap(Map<String, dynamic> map) => ReloadCard(
        id: map['id'] as String,
        cardNumber: map['cardNumber'] as String? ?? '',
        batchId: map['batchId'] as String? ?? '',
        supplier: map['supplier'] as String? ?? '',
        value: (map['value'] as num).toDouble(),
        cost: (map['cost'] as num?)?.toDouble() ?? 0.0,
        status: map['status'] as String,
        customerPhone: map['customerPhone'] as String?,
        customerName: map['customerName'] as String?,
        createdAt: DateTime.parse(map['createdAt'] as String),
        usedAt: DateTime.parse(
          (map['usedAt'] as String?)?.isNotEmpty == true
              ? (map['usedAt'] as String)
              : (map['createdAt'] as String),
        ),
        notes: map['notes'] as String?,
        paidFrom: map['paidFrom'] as String? ?? '',
      );

  ReloadCard copyWith({
    String? id,
    String? cardNumber,
    String? batchId,
    String? supplier,
    double? value,
    double? cost,
    String? status,
    String? customerPhone,
    String? customerName,
    DateTime? createdAt,
    DateTime? usedAt,
    String? notes,
    String? paidFrom,
  }) =>
      ReloadCard(
        id: id ?? this.id,
        cardNumber: cardNumber ?? this.cardNumber,
        batchId: batchId ?? this.batchId,
        supplier: supplier ?? this.supplier,
        value: value ?? this.value,
        cost: cost ?? this.cost,
        status: status ?? this.status,
        customerPhone: customerPhone ?? this.customerPhone,
        customerName: customerName ?? this.customerName,
        createdAt: createdAt ?? this.createdAt,
        usedAt: usedAt ?? this.usedAt,
        notes: notes ?? this.notes,
        paidFrom: paidFrom ?? this.paidFrom,
      );
}