import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../database/database_service.dart';
import '../models/cart_item.dart';

/// Tracks how far this terminal's stock has drifted from the server's copy.
///
/// The server owns stock (it is the only machine that moves FIFO batches), so a
/// client never sends an absolute quantity — that would clobber a bill the
/// server rang up in the same second. Instead it keeps a *baseline*: the
/// quantities it last received from the server. Any local movement (wastage,
/// goods received, repack, a refund restock or a manual correction) shows up as
/// a difference from that baseline, and only the difference is forwarded.
///
/// A bill this terminal rang up itself is the one movement the server already
/// applies (through the sale queue), so [noteLocalSale] folds it into the
/// baseline and keeps it out of the delta.
///
/// IMPORTANT: this class only ever moves the *baseline* in SharedPreferences.
/// It never writes product quantities — the shop's stock lives in the database
/// and is only ever changed by the sale/GRN/wastage/refund flows themselves.
class StockSync {
  StockSync._();

  static const String _baseKey = 'stock_sync_base';
  static const double _epsilon = 0.0001;

  /// Every read-modify-write of the baseline runs through this chain, so a bill
  /// or a wastage recorded while a catalog re-anchor is in flight can never be
  /// swallowed by the re-anchor's own write.
  static Future<void> _chain = Future<void>.value();

  static Future<T> _serialise<T>(Future<T> Function() action) {
    final run = _chain.then((_) => action());
    _chain = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  static Future<Map<String, double>> _loadBase() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_baseKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return decoded.map(
        (key, value) =>
            MapEntry(key.toString(), (value as num?)?.toDouble() ?? 0),
      );
    } catch (_) {
      return {};
    }
  }

  static Future<void> _saveBase(Map<String, double> base) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_baseKey, jsonEncode(base));
  }

  /// This terminal's current on-hand quantity per product id.
  ///
  /// Captured *before* a catalog pull overwrites the local rows, so
  /// [setFromCatalog] can tell how much of the local value is a movement the
  /// server has not been told about yet.
  static Future<Map<String, double>> localQuantities() async {
    final products = await DatabaseService().getAllProducts();
    return {for (final product in products) product.id: product.quantity};
  }

  /// Re-anchors the baseline to a fresh catalog pull. Only the products in the
  /// payload move; a locally created product keeps whatever it had.
  ///
  /// [localBefore] is this PC's quantity per product *before* the pull
  /// overwrote them. When it is supplied, a movement that has not reached the
  /// server yet is carried across the re-anchor instead of being silently
  /// dropped: the baseline is placed *behind* the server quantity by exactly
  /// the unsent delta, so the movement stays pending and is sent next cycle.
  static Future<void> setFromCatalog(
    Iterable<Map<String, dynamic>> products, {
    Map<String, double>? localBefore,
  }) =>
      _serialise(() async {
        final base = await _loadBase();
        var changed = false;
        for (final product in products) {
          final id = product['id'] as String?;
          if (id == null) continue;
          final serverQty = (product['quantity'] as num?)?.toDouble() ?? 0;
          final anchor = base[id];
          var next = serverQty;
          if (anchor != null && localBefore != null) {
            final local = localBefore[id];
            if (local != null) {
              final unsent = local - anchor; // movement not yet acknowledged
              if (unsent.abs() >= _epsilon) {
                next = serverQty - unsent;
              }
            }
          }
          base[id] = next;
          changed = true;
        }
        if (changed) await _saveBase(base);
      });

  /// Folds a bill this terminal just rang up into the baseline, so the queue
  /// (which already moves the server's stock) is the only place it counts.
  static Future<void> noteLocalSale(Iterable<CartItem> items) =>
      _serialise(() async {
        final base = await _loadBase();
        if (base.isEmpty) return; // No baseline yet; the first pull sets one.
        var changed = false;
        for (final item in items) {
          final current = base[item.product.id];
          if (current == null) continue;
          base[item.product.id] = current - item.stockQuantity;
          changed = true;
        }
        if (changed) await _saveBase(base);
      });

  /// Stock this terminal moved that the server has not been told about yet.
  /// Empty when everything is in step or no catalog has been pulled.
  static Future<List<Map<String, dynamic>>> pendingDeltas() =>
      _serialise(() async {
        final base = await _loadBase();
        if (base.isEmpty) return const <Map<String, dynamic>>[];
        final products = await DatabaseService().getAllProducts();
        final deltas = <Map<String, dynamic>>[];
        for (final product in products) {
          final anchor = base[product.id];
          if (anchor == null) continue;
          final delta = product.quantity - anchor;
          if (delta.abs() < _epsilon) continue;
          deltas.add({'id': product.id, 'delta': delta});
        }
        return deltas;
      });

  /// Marks the stock movements the server acknowledged as delivered, by folding
  /// the *sent* deltas back into the baseline.
  ///
  /// Anchoring to the delta (not to today's local quantity) is what keeps a
  /// wastage/GRN that lands while the request is in flight from being absorbed
  /// silently: it stays a fresh, unsent delta for the next cycle.
  static Future<void> commitDeltas(
    Iterable<Map<String, dynamic>> sent,
  ) =>
      _serialise(() async {
        final base = await _loadBase();
        if (base.isEmpty) return;
        var changed = false;
        for (final delta in sent) {
          final id = delta['id'] as String?;
          final amount = (delta['delta'] as num?)?.toDouble();
          if (id == null || amount == null) continue;
          final current = base[id];
          if (current == null) continue;
          base[id] = current + amount;
          changed = true;
        }
        if (changed) await _saveBase(base);
      });
}
