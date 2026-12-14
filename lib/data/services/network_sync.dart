import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'pos_client.dart';

/// Connects the POS UI to the [PosClient] when a server is available. Sales
/// are pushed fire-and-forget from the sale flow; anything not yet delivered
/// is persisted to an offline queue and re-sent once the server shows up.
class ServerSync {
  ServerSync._();
  static final ServerSync instance = ServerSync._();

  static const String _pendingKey = 'pending_push_sales';

  PosClient? _client;

  /// Set by the network layer when a server is reachable/unreachable.
  String? baseUrl;
  bool get connected => baseUrl != null;

  String? lastError;

  /// Every read-modify-write of the pending queue runs through this chain.
  ///
  /// `enqueueSale` (a new bill) and `flushPending` (the 20-second retry loop
  /// and every reconnect) both used to read the list, `await` the network, then
  /// write the whole list back. On a slow/unreachable WiFi link that window is
  /// several seconds wide, and the flush's final write silently dropped any
  /// bill queued in between. The queue is the only record a bill was never
  /// delivered, so losing an entry loses a real sale from the admin PC's
  /// reports.
  Future<void> _queueChain = Future<void>.value();

  Future<T> _serialised<T>(Future<T> Function() action) {
    final run = _queueChain.then((_) => action());
    // Keep the chain alive after a failure; the error still reaches the caller.
    _queueChain = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  /// Invoked whenever local shop data changes, so the network layer can push
  /// straight away instead of waiting for the next 10-second heartbeat.
  /// Wired up by [NetworkProvider]; a null callback just means "no networking".
  void Function()? onLocalDataChanged;

  /// Number of bills still waiting to reach the shop server. Never throws:
  /// a failure here only means "show 0", and no caller ever writes the result
  /// back, so the queue itself cannot be damaged by it.
  Future<List<Map<String, dynamic>>> pendingSales() async {
    try {
      return await _serialised(_readPending);
    } catch (e) {
      lastError = 'Reading the queued sales failed: $e';
      return const [];
    }
  }

  /// Unlocked read; only ever called from inside a [_serialised] action.
  Future<List<Map<String, dynamic>>> _readPending() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getStringList(_pendingKey) ?? const [];
    final sales = <Map<String, dynamic>>[];
    for (final entry in raw) {
      try {
        final decoded = jsonDecode(entry);
        if (decoded is Map) {
          sales.add(Map<String, dynamic>.from(decoded));
        }
      } catch (_) {
        // Skip a corrupt/truncated entry rather than throwing: one bad element
        // used to break `pendingSales()` for every caller, so the new sale was
        // never queued AND the exception escaped NetworkProvider.init(), which
        // dropped the app into standalone mode and never started networking.
      }
    }
    return sales;
  }

  Future<void> _persistPending(List<Map<String, dynamic>> sales) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _pendingKey,
      sales.map((e) => jsonEncode(e)).toList(),
    );
  }

  /// Register a completed sale for delivery. Sends immediately when a server
  /// is connected, otherwise queues it for the next connection.
  ///
  /// Never throws: this is called with `unawaited()` straight out of the sale
  /// flow, so an error must land in [lastError] (shown in Settings) instead of
  /// becoming an unhandled async error.
  Future<void> enqueueSale(Map<String, dynamic> saleMap) async {
    try {
      await _serialised(() async {
        if (_client != null && await _tryPush(saleMap)) {
          return; // Delivered on the spot; nothing to queue.
        }
        final pending = await _readPending();
        pending.add(saleMap);
        await _persistPending(pending);
      });
    } catch (e) {
      lastError = 'Queuing a sale for the server failed: $e';
    }
  }

  /// Drops every queued sale without sending it. Used when the reports are
  /// reset, so bills from before the wipe are not re-pushed into the server.
  Future<void> clearPending() async {
    try {
      await _serialised(() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(_pendingKey);
      });
    } catch (e) {
      lastError = 'Clearing the queued sales failed: $e';
    }
  }

  /// Called after (re)connecting so queued sales are delivered.
  Future<void> flushPending({String? url}) async {
    try {
      await _serialised(() async {
        if (url != null) {
          _client = PosClient(url);
          baseUrl = url;
        }
        if (_client == null) {
          return;
        }
        final pending = await _readPending();
        if (pending.isEmpty) {
          return;
        }
        // Only the sales the server actually accepted are dropped. Anything
        // that fails stays queued, and a bill added while this loop runs is
        // re-read under the same lock below, so it can never be clobbered.
        final delivered = <String>[];
        for (final sale in pending) {
          if (await _tryPush(sale)) {
            delivered.add(_saleKey(sale));
          }
        }
        if (delivered.isEmpty) {
          return;
        }
        final remaining = await _readPending();
        remaining.removeWhere((s) => delivered.contains(_saleKey(s)));
        await _persistPending(remaining);
      });
    } catch (e) {
      lastError = 'Sending the queued sales failed: $e';
    }
  }
  /// Identity of one queued bill (its id, falling back to the invoice number
  /// so an entry written by an older build still matches).
  String _saleKey(Map<String, dynamic> sale) =>
      (sale['id'] ?? sale['invoiceNumber'] ?? jsonEncode(sale)).toString();

  void clearConnection() {
    _client = null;
    baseUrl = null;
  }

  /// Reports a local change (bill, expense, GRN, wastage, product edit…). The
  /// network layer registers [onLocalDataChanged] to push it immediately
  /// instead of waiting for the periodic heartbeat.
  void notifyLocalDataChanged() {
    try {
      onLocalDataChanged?.call();
    } catch (_) {
      // A sync nudge must never break the screen that saved the record.
    }
  }

  Future<bool> _tryPush(Map<String, dynamic> saleMap) async {
    try {
      await _client!.pushSale(saleMap);
      lastError = null;
      return true;
    } catch (e) {
      lastError = e.toString();
      return false;
    }
  }
}
