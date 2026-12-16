import 'package:flutter/foundation.dart';

import '../../data/database/database_service.dart';
import '../../data/models/activity_log.dart';

/// Loads the shop's activity log — who did what, when — for the Activity Log
/// screen. Read-only: the entries are written by the modules themselves.
class ActivityLogProvider extends ChangeNotifier {
  final DatabaseService _db = DatabaseService();

  List<ActivityLogEntry> _entries = const [];
  bool _loading = false;
  String? _error;
  String _category = '';
  DateTime? _from;
  DateTime? _to;

  List<ActivityLogEntry> get entries => _entries;
  bool get isLoading => _loading;
  String? get error => _error;
  String get category => _category;
  DateTime? get from => _from;
  DateTime? get to => _to;

  Future<void> load({
    String? category,
    DateTime? from,
    DateTime? to,
  }) async {
    _loading = true;
    _error = null;
    if (category != null) _category = category;
    _from = from;
    _to = to;
    notifyListeners();
    try {
      _entries = await _db.getActivityLog(
        limit: 2000,
        category: _category.isEmpty ? null : _category,
        from: _from,
        to: _to,
      );
    } catch (e) {
      _error = 'Could not load the activity log.';
      _entries = const [];
    } finally {
      _loading = false;
      notifyListeners();
    }
  }
}
