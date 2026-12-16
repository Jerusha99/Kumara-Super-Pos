import 'package:uuid/uuid.dart';

class ActivityLogEntry {
  ActivityLogEntry({
    String? id,
    DateTime? createdAt,
    required this.userId,
    required this.userName,
    required this.userRole,
    required this.category,
    required this.action,
    required this.entityType,
    required this.entityId,
    required this.entityName,
    required this.detail,
    this.oldValue = '',
    this.newValue = '',
  })  : id = id ?? const Uuid().v4(),
        createdAt = createdAt ?? DateTime.now();

  final String id;
  final DateTime createdAt;
  final String userId;
  final String userName;
  final String userRole;
  final String category;
  final String action;
  final String entityType;
  final String entityId;
  final String entityName;
  final String detail;
  final String oldValue;
  final String newValue;

  factory ActivityLogEntry.fromMap(Map<String, dynamic> map) => ActivityLogEntry(
        id: map['id'] as String,
        createdAt: DateTime.parse(map['createdAt'] as String),
        userId: map['userId'] as String? ?? '',
        userName: map['userName'] as String? ?? '',
        userRole: map['userRole'] as String? ?? '',
        category: map['category'] as String? ?? '',
        action: map['action'] as String? ?? '',
        entityType: map['entityType'] as String? ?? '',
        entityId: map['entityId'] as String? ?? '',
        entityName: map['entityName'] as String? ?? '',
        detail: map['detail'] as String? ?? '',
        oldValue: map['oldValue'] as String? ?? '',
        newValue: map['newValue'] as String? ?? '',
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'createdAt': createdAt.toIso8601String(),
        'userId': userId,
        'userName': userName,
        'userRole': userRole,
        'category': category,
        'action': action,
        'entityType': entityType,
        'entityId': entityId,
        'entityName': entityName,
        'detail': detail,
        'oldValue': oldValue,
        'newValue': newValue,
      };
}
