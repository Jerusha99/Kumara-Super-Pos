import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/database/database_service.dart';
import '../../data/models/shop_settings.dart';
import '../../data/services/network_sync.dart';
import '../../data/services/pos_client.dart';
import '../../data/services/pos_discovery.dart';
import '../../data/services/pos_server.dart';
import '../../data/services/stock_sync.dart';
import '../widgets/product_image.dart';

enum NetworkMode { standalone, server, client }

enum ClientConnectState { idle, connecting, connected, offline }

/// Coordinates the LAN link:
///   - Server mode (admin PC): runs [PosServer] so cashiers/mobile can reach
///     the single live database.
///   - Client mode (cashier PC): auto-discovers the server, connects, keeps
///     the health ping alive, pulls the catalog, and flushes queued sales.
class NetworkProvider extends ChangeNotifier {
  final PosServer _server = PosServer();
  final PosDiscovery _discovery = PosDiscovery();
  Timer? _pingTimer;
  Timer? _catalogRefreshTimer;
  ShopSettings _settings = ShopSettings();
  int _syncGeneration = 0;

  /// SharedPreferences key holding the last catalog revision this PC applied.
  static const String _catalogRevisionKey = 'last_catalog_revision';
  static const String _expectedImagesKey = 'expected_product_images';

  /// Picture files this PC has already handed to the server. Lets the upload
  /// step skip even its tiny name-list request once every local picture is
  /// across, and is rebuilt automatically if the server loses them.
  static const String _uploadedImagesKey = 'uploaded_product_images';

  /// When [_uploadedImagesKey] was last verified against the server.
  static const String _uploadedImagesCheckedAtKey =
      'uploaded_product_images_checked_at';

  /// How often the upload step re-verifies its whole list against the server
  /// even when it believes nothing is missing. A server restored from an older
  /// backup can lose pictures this PC still holds; without this the memory
  /// above would leave those as permanent placeholders.
  static const Duration _imagesReverifyInterval = Duration(minutes: 10);

  /// Cached picture-name set, so the 2-second "nothing changed" sync tick does
  /// not re-read the whole product table and re-check every image file. Local
  /// writes invalidate it immediately (see [_kickSyncImmediate]).
  Set<String>? _localImageNamesCache;
  DateTime? _localImageNamesCachedAt;
  static const Duration _localImageNamesTtl = Duration(seconds: 30);

  /// SharedPreferences keys for the financial (sales/expenses/wastage) mirror.
  static const String _mirrorRevisionKey = 'last_financial_revision';
  static const String _mirrorWatermarkKey = 'financial_mirror_watermark';

  /// Where the next upward push of this machine's expenses/wastage starts, and
  /// the report-reset stamp last seen from the server.
  static const String _pushWatermarkKey = 'financial_push_watermark';
  static const String _resetTokenKey = 'reports_reset_token';

  /// Set once a terminal has been handed the one-off mirror bootstrap below.
  static const String _mirrorRepairKey = 'mirror_bootstrap_repaired_v1';

  /// Set once a terminal has been told the activity log is now mirrored.
  ///
  /// `activity_log` used to be written only to the local database and never
  /// synced, so a machine that has been running for a while holds a revision and
  /// watermark that say "in step" while the other PC's activity rows were never
  /// fetched. A normal incremental sync would only ever pull rows dated after the
  /// watermark, so the older history would stay missing for ever. This one-off
  /// forgets the two markers once per machine so the next sync re-reads the
  /// bootstrap window and fills the log in. Rows are merged by primary key, so
  /// re-pulling what is already here is harmless.
  static const String _activityMirrorRepairKey =
      'activity_log_mirror_repaired_v1';

  /// How far back a mirror pull re-reads rows it already has. The gap is the
  /// window in which a row could be committed while a request is in flight;
  /// re-sending is harmless because rows are replaced by primary key, and it
  /// guarantees nothing is ever silently skipped.
  static const Duration _mirrorOverlap = Duration(minutes: 1);

  /// How often a connected client re-checks the server for changes. This is a
  /// tiny ~100-byte request (not a catalog download), so a short interval keeps
  /// the tills in step with almost no delay and without spending WiFi data.
  /// Content changes also trigger an immediate push (see [_kickSync]).
  static const Duration _catalogRefreshInterval = Duration(seconds: 2);

  NetworkMode mode = NetworkMode.standalone;
  ClientConnectState connectState = ClientConnectState.idle;
  bool serverRunning = false;
  String serverStatus = 'Stopped';

  /// Display name (shop name) of the connected server.
  String? serverName;
  String? serverUrl;
  String? serverLocalAddress;
  DateTime? lastSyncAt;
  String lastError = '';
  int pendingCount = 0;

  /// Invoked after a successful catalog sync so callers can reload providers.
  VoidCallback? onCatalogSynced;

  /// Invoked when this PC is the server and another terminal pushes a sale in,
  /// so the host's own stock/dashboard refreshes without a manual reload.
  VoidCallback? onRemoteSaleReceived;

  /// Incremented every time the catalog is refreshed.
  int get syncGeneration => _syncGeneration;

  /// Bumped every time another terminal pushes a sale into this server.
  /// Screens showing money (Reports, dashboard) watch this to reload their
  /// figures instead of showing stale profit/loss.
  int remoteSaleTick = 0;

  /// Bumped when mirrored billing rows land on this client, so Reports and the
  /// dashboard repaint with the shop-wide figures instead of this machine's.
  int financialTick = 0;

  /// Invoked after mirrored money rows were applied (client mode only).
  VoidCallback? onFinancialsSynced;

  /// When this machine last pulled the shop's money figures. Surfaced in
  /// Settings so "is it syncing?" has a visible answer.
  DateTime? lastFinancialSyncAt;

  /// Debounces the "local data changed" nudges so a flurry of writes (saving a
  /// full GRN line set) only kicks one immediate sync.
  Timer? _localSyncDebounce;

  /// Guards the money cycle so the heartbeat and the catalog refresh can never
  /// run two overlapping push/pull passes.
  bool _moneyBusy = false;

  /// Guards the catalog pull against overlapping runs (heartbeat + the
  /// immediate "data changed" kick + the catalog timer).
  bool _catalogBusy = false;

  /// How many consecutive sync cycles may keep the catalog pull deferred while
  /// the server rejects rows/stock. Deferring protects an unsent stock movement
  /// from a fresh pull, but a rejection the server will never accept must not
  /// freeze prices and images forever, so after this many tries the catalog is
  /// refreshed anyway and the rows keep retrying in the background.
  static const int _maxPushRejectStreak = 6;
  int _pushRejectStreak = 0;

  bool get isConnected =>
      mode == NetworkMode.server ||
      (mode == NetworkMode.client && connectState == ClientConnectState.connected);

  String get statusLabel {
    switch (mode) {
      case NetworkMode.server:
        return serverRunning ? 'Server running' : 'Server stopped';
      case NetworkMode.client:
        switch (connectState) {
          case ClientConnectState.connected:
            return 'Connected to $serverName';
          case ClientConnectState.connecting:
            return 'Looking for the shop server…';
          case ClientConnectState.offline:
            return 'Offline — server not found';
          case ClientConnectState.idle:
            return 'Not connected';
        }
      case NetworkMode.standalone:
        return 'Standalone (offline)';
    }
  }

  /// Boots networking according to the saved settings. Safe to call once at
  /// app startup (and again after settings change).
  Future<void> init() async {
    try {
      final settings = await DatabaseService().getShopSettings();
      _settings = settings;
      await applySettings(settings);
    } catch (e) {
      // Database not ready yet or networking failed — stay standalone.
      lastError = 'Network init failed: $e';
      mode = NetworkMode.standalone;
    }
  }

  Future<void> applySettings(ShopSettings settings) async {
    _settings = settings;
    pendingCount = (await ServerSync.instance.pendingSales()).length;

    final newMode =
        settings.isServerMode ? NetworkMode.server : NetworkMode.client;
    if (newMode == NetworkMode.server) {
      await stopClient();
      mode = NetworkMode.server;
      // Always stop a server that is already running first. `PosServer.start()`
      // returns immediately when it is up, so without this a changed port or
      // shop name would silently keep the OLD listener and Settings would
      // claim "applied" while terminals still dial the old port.
      await stopServer();
      await startServer();
    } else {
      await stopServer();
      mode = NetworkMode.client;
      await startClient();
    }
    notifyListeners();
  }

  // ============== SERVER MODE ==============

  Future<void> startServer() async {
    try {
      await _server.start(_settings);
      serverRunning = true;
      serverStatus = _server.status;
      serverLocalAddress = await _server.localHttpUrl();
      // This PC *is* the authoritative copy, so an edit made here is already
      // where every terminal will pull it from. Queueing it for an upload that
      // can never happen would only grow the table.
      DatabaseService().queueProductEditsForSync = false;
      // A sale pushed in from another terminal should refresh this machine's
      // own stock and dashboard right away.
      _server.onSaleRecorded = () {
        remoteSaleTick++;
        notifyListeners();
        onRemoteSaleReceived?.call();
      };
      // Money rows pushed up by a terminal (or a report reset) must repaint
      // this PC's own dashboard and Reports too.
      _server.onMirrorChanged = () {
        financialTick++;
        notifyListeners();
        onFinancialsSynced?.call();
      };
      // This PC is the single source of truth; the local DB already has all
      // sales, so nothing to push. Still flush anything queued from earlier.
      unawaited(ServerSync.instance.flushPending(url: serverLocalAddress));
    } catch (e) {
      serverRunning = false;
      serverStatus = 'Failed to start: $e';
      lastError = e.toString();
    }
    notifyListeners();
  }

  Future<void> stopServer() async {
    await _server.stop();
    serverRunning = false;
    serverStatus = _server.status;
    ServerSync.instance.clearConnection();
  }

  // ============== CLIENT MODE ==============

  Future<void> startClient() async {
    connectState = ClientConnectState.connecting;
    notifyListeners();

    // Edits made on this PC now have to reach the host (the mirror only ever
    // ships *new* product rows upwards), so remember them for the push.
    DatabaseService().queueProductEditsForSync = true;

    _discovery.onDiscovered = (pos) {
      unawaited(_tryConnectTo(pos));
    };

    if (_settings.useAutoDiscovery) {
      try {
        await _discovery.start();
      } catch (e) {
        lastError = 'Auto-detect could not start: $e';
        // Keep going: the HTTP fallback below still works.
      }
    } else {
      _discovery.stop();
    }

    // Try the saved address over plain HTTP first: it works even when the
    // router or firewall drops UDP discovery packets (very common on shop
    // networks). Without this a terminal whose UDP probe fails would never
    // connect at all — no catalog, no images, no live figures.
    if (_settings.serverIpFallback.trim().isNotEmpty) {
      unawaited(_tryHttpFallback().catchError((_) {}));

      final hostRaw = _settings.serverIpFallback.trim();
      // Support http://host:port or just IP (port = settings.networkPort).
      final (host, port) = _parseFallback(hostRaw);
      unawaited(_discovery
          .probeFallback(host, port ?? _settings.networkPort)
          .then((fallback) {
        if (fallback != null) {
          unawaited(_tryConnectTo(fallback));
        }
      }).catchError((_) {}));
    }

    ServerSync.instance.onLocalDataChanged = _kickSyncImmediate;

    // One-off repair for terminals that lost bills to the reset bug fixed in
    // _syncFinancials (see below): forget the mirror watermark and revision once
    // so the first sync re-reads the whole bootstrap window instead of trusting
    // a revision that says "in step" while history is missing. Rows are merged
    // by primary key, so re-pulling what is already here is harmless.
    await _repairMirrorBootstrapOnce();

    // One-off repair for the activity log, which was not mirrored at all before
    // this build: a machine already "in step" would never re-read the other
    // PC's older activity rows, so its log would stay incomplete. Forget the
    // watermark and revision once per machine so the next sync refills it.
    await _repairActivityMirrorOnce();

    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 10), (_) async {
      if (connectState == ClientConnectState.connected) {
        _pingConnectedServer();
        // Money rides the heartbeat too, so a bill or an expense recorded on
        // either PC reaches the other within ~10 seconds.
        final url = serverUrl;
        if (url != null) {
          unawaited(_syncMoney(PosClient(url)));
        }
      } else {
        _retryDiscovery();
      }
    });

    // Live catalog refresh: while connected, re-check the server's revision
    // every so often and pull changes automatically (stock moved on the admin
    // PC shows up on this terminal without the user touching anything).
    _catalogRefreshTimer?.cancel();
    _catalogRefreshTimer =
        Timer.periodic(_catalogRefreshInterval, (_) async {
      final url = serverUrl;
      if (url == null ||
          connectState != ClientConnectState.connected ||
          mode != NetworkMode.client) {
        return;
      }
      try {
        // Re-send any sale that failed to push: without this a single failed
        // POST would leave the revenue stuck in the queue, so the admin PC's
        // profit report would never include it.
        await ServerSync.instance.flushPending();
        await _syncCatalog(PosClient(url));
        await _syncMoney(PosClient(url));
        pendingCount = (await ServerSync.instance.pendingSales()).length;
        notifyListeners();
      } catch (_) {
        // Next tick retries; a transient blip must not kill the timer.
      }
    });
  }

  void _kickSyncImmediate() {
    // A local product/picture change must not wait for the image-name cache to
    // expire, or a newly added photo would not reach the server for 30 seconds.
    _localImageNamesCache = null;
    _localImageNamesCachedAt = null;
    _localSyncDebounce?.cancel();
    _localSyncDebounce = Timer(const Duration(milliseconds: 1200), () async {
      final url = serverUrl;
      if (url == null ||
          connectState != ClientConnectState.connected ||
          mode != NetworkMode.client) {
        return;
      }
      try {
        await ServerSync.instance.flushPending();
        await _syncMoney(PosClient(url));
        await _syncCatalog(PosClient(url));
        pendingCount = (await ServerSync.instance.pendingSales()).length;
        notifyListeners();
      } catch (_) {
        // Swallow and retry on the next heartbeat.
      }
    });
  }

  (String, int?) _parseFallback(String raw) {
    var host = raw.trim();
    var port = _settings.networkPort;
    final scheme = 'http://';
    if (host.startsWith(scheme)) {
      host = host.substring(scheme.length);
    }
    final slash = host.indexOf('/');
    if (slash >= 0) {
      host = host.substring(0, slash);
    }
    final colon = host.lastIndexOf(':');
    if (colon > 0) {
      final parsedPort = int.tryParse(host.substring(colon + 1));
      if (parsedPort != null) {
        port = parsedPort;
        host = host.substring(0, colon);
      }
    }
    return (host, port);
  }

  Future<void> stopClient() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    _catalogRefreshTimer?.cancel();
    _catalogRefreshTimer = null;
    await _discovery.stop();
    connectState = ClientConnectState.idle;
    serverName = null;
    serverUrl = null;
    ServerSync.instance.clearConnection();
  }

  Future<void> _tryConnectTo(DiscoveredPos pos) async {
    final baseUrl = pos.baseUrl;
    if (baseUrl == null) {
      return;
    }
    if (connectState == ClientConnectState.connected && serverUrl == baseUrl) {
      if (serverName != pos.shopName) {
        serverName = pos.shopName;
        notifyListeners();
      }
      return;
    }
    try {
      final health = await PosClient(baseUrl).fetchHealth();
      await _establishConnection(baseUrl, health);
    } catch (e) {
      if (connectState != ClientConnectState.connected) {
        lastError = 'Server at ${pos.sourceAddress.address} not responding: $e';
        notifyListeners();
      }
    }
  }

  /// Direct HTTP probe of the saved fallback address (`192.168.8.122:8080`).
  ///
  /// Deliberately skips UDP discovery: on shop networks the firewall or router
  /// often allows plain HTTP but drops multicast/unicast discovery packets, and
  /// a terminal that only ever tried UDP would stay disconnected forever —
  /// which is exactly what "no images and no live data" looks like. Costs one
  /// tiny `/api/health` request.
  Future<void> _tryHttpFallback() async {
    final raw = _settings.serverIpFallback.trim();
    if (raw.isEmpty) {
      return;
    }
    final (host, port) = _parseFallback(raw);
    if (host.isEmpty) {
      return;
    }
    final baseUrl = 'http://$host:${port ?? _settings.networkPort}';
    if (connectState == ClientConnectState.connected &&
        serverUrl == baseUrl) {
      return;
    }
    try {
      final health = await PosClient(baseUrl).fetchHealth();
      await _establishConnection(baseUrl, health);
    } catch (_) {
      if (connectState != ClientConnectState.connected) {
        lastError = 'No answer from $baseUrl — check WiFi and firewall';
        notifyListeners();
      }
    }
  }

  /// Shared connect path, whether the server was found by discovery or dialed
  /// directly by URL.
  Future<void> _establishConnection(
    String baseUrl,
    (String, String, String) health,
  ) async {
    if (connectState == ClientConnectState.connected &&
        serverUrl == baseUrl) {
      return;
    }
    serverUrl = baseUrl;
    serverName = health.$1;
    connectState = ClientConnectState.connected;
    lastError = '';
    notifyListeners();

    // Push this machine's queued sales FIRST: the server deducts its stock
    // then, so the catalog pulled below already carries this terminal's own
    // sales. (The other order let a stale server quantity overwrite the local
    // deduction until the next refresh.)
    await ServerSync.instance.flushPending(url: serverUrl);
    // Fresh catalog so the cashier terminal always sells at server prices.
    await _syncCatalog(PosClient(baseUrl));
    // Then the shop's money: push this machine's own expenses/wastage up, and
    // pull everything back so daily income and profit are the whole shop's —
    // not just the bills this terminal rang up itself.
    await _syncMoney(PosClient(baseUrl));
    pendingCount = (await ServerSync.instance.pendingSales()).length;
    notifyListeners();
    // Make sure the UI repaints even if this connection finished before the
    // screens registered their reload callback (startup race).
    onCatalogSynced?.call();
  }

  Future<void> _syncCatalog(PosClient client) async {
    if (_catalogBusy) return;
    _catalogBusy = true;
    try {
      // Cheap check first: if the server's catalog hasn't changed since our
      // last sync, skip the full download entirely (the images and rows are
      // already cached locally) — this is what keeps WiFi usage tiny.
      String? revision;
      try {
        revision = await client.fetchCatalogRevision();
      } catch (_) {
        revision = null; // Older server without revision support: always pull.
      }

      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getString(_catalogRevisionKey);

      if (revision != null && revision.isNotEmpty && last == revision) {
        // No row changes — reuse the local catalog (cheap, saves WiFi). Pictures
        // are still checked, using the local product table as the source of
        // truth: an upgrade from an earlier build has a saved revision but no
        // recorded image list, and trusting that list alone left every
        // placeholder on that machine for good.
        final names = await _localImageNames();
        final healed = await _syncImages(client, names);
        lastSyncAt = DateTime.now();
        if (healed > 0) {
          onCatalogSynced?.call(); // Re-render the freshly cached pictures.
        }
        return;
      }

      // Push this terminal's own changes (including any stock it already moved)
      // before overwriting the local catalog below, so a fresh pull can never
      // erase a movement still waiting to reach the server.
      if (!await _pushLocalChanges(client)) {
        lastError = 'Catalog sync deferred: unsent changes still queued';
        return;
      }

      final catalog = await client.fetchCatalog();
      final products = (catalog['products'] as List? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final categories = (catalog['categories'] as List? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final customers = (catalog['customers'] as List? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final suppliers = (catalog['suppliers'] as List? ?? [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();

      // Capture this PC's own quantities BEFORE the catalog pull overwrites
      // the local rows, so an unsent stock movement (wastage, GRN, manual
      // correction) is carried across the re-anchor below instead of being
      // dropped. This never writes stock; it only keeps the sync baseline
      // honest.
      final localBefore = await StockSync.localQuantities();

      await DatabaseService().upsertCatalog(
        products: products,
        categories: categories,
        customers: customers,
        suppliers: suppliers,
      );
      // Adopt the admin PC's label-scale layout (server → counter), so the
      // cashier machine decodes scale labels with no local setup.
      final scale = catalog['scale'];
      if (scale is Map) {
        await DatabaseService().applyScaleSettingsFromServer(
          Map<String, dynamic>.from(scale),
        );
      }
      // Re-anchor the stock baseline to the server's quantities we just
      // pulled, keeping any not-yet-sent local movement pending on top of it.
      await StockSync.setFromCatalog(products, localBefore: localBefore);

      // Pull any product pictures this machine does not have yet (cached once).
      final wanted = _imageNamesFrom(products);
      await _syncImages(client, wanted);
      // Remember what we need so the no-change path can still retry misses.
      await prefs.setStringList(_expectedImagesKey, wanted.toList());
      _localImageNamesCache = wanted;
      _localImageNamesCachedAt = DateTime.now();

      if (revision != null && revision.isNotEmpty) {
        await prefs.setString(_catalogRevisionKey, revision);
      }
      _syncGeneration++;
      lastSyncAt = DateTime.now();
      onCatalogSynced?.call();
    } catch (e) {
      lastError = 'Catalog sync failed: $e';
    } finally {
      _catalogBusy = false;
    }
  }

  /// One sync cycle: push this terminal's own records and stock movements up to
  /// the server, then pull the whole shop's data back down.
  ///
  /// Runs on the 10-second heartbeat, so a bill, an expense, a wastage record, a
  /// reload card or a repack entered on either PC shows on the other within a
  /// few seconds. Both halves are gated by a cheap revision/watermark check, so
  /// an idle link costs a few hundred bytes — not the whole day's data.
  Future<void> _syncMoney(PosClient client) async {
    if (_moneyBusy) return;
    _moneyBusy = true;
    try {
      final pushed = await _pushLocalChanges(client);
      // Pictures ride the same beat as the rows that reference them: a product
      // created on this PC reaches the server here, and its photo follows in
      // the same cycle. Only genuinely new files cost anything (see
      // [_uploadLocalImages]); when there are none this is a no-op.
      if (pushed) {
        await _uploadLocalImages(client);
        // …and then the item *details* edited here (new photo, corrected
        // price, renamed item), which the mirror cannot carry.
        await _pushCatalogEdits(client);
      }
      await _syncFinancials(client);
    } catch (e) {
      // Both halves swallow their own errors; this is belt-and-braces so an
      // unawaited call from the heartbeat can never throw.
      lastError = 'Sync failed: $e';
    } finally {
      _moneyBusy = false;
    }
  }

  /// The in-flight upward push, shared by every caller so the 10s money
  /// heartbeat and the 20s catalog refresh can never advance the watermark at
  /// the same time. A second caller awaits the first push instead of being told
  /// (wrongly) that there are still unsent changes.
  Future<bool>? _pushFuture;

  /// Sends everything this machine recorded since the last successful push —
  /// expenses, wastage, reload cards, refunds, repack runs, goods received,
  /// purchase orders and supplier payments — plus any stock it moved itself.
  ///
  /// Bills are deliberately NOT sent here: they travel through the sale queue,
  /// which also moves stock. Only rows newer than the last successful push are
  /// sent, so this stays a tiny request.
  ///
  /// Returns true when there is nothing left to send (or the push succeeded) and
  /// false when the records are still unsent — the caller must not overwrite the
  /// local catalog in that case.
  Future<bool> _pushLocalChanges(PosClient client) {
    return _pushFuture ??= _runPushLocalChanges(client).whenComplete(() {
      _pushFuture = null;
    });
  }

  Future<bool> _runPushLocalChanges(PosClient client) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final sinceRaw = prefs.getString(_pushWatermarkKey);
      final since = sinceRaw == null ? null : DateTime.tryParse(sinceRaw);

      final tables = await DatabaseService().mirrorRowsSince(since);
      // Bills travel through the sale queue (which assigns the server's own
      // invoice number), so they must not be pushed verbatim here.
      tables.remove('sales');

      final hasRows = tables.values.any(
        (rows) => rows is List && rows.isNotEmpty,
      );
      final sentRows = tables.values
          .whereType<List>()
          .fold<int>(0, (sum, rows) => sum + rows.length);
      // Stock this terminal moved itself, sent as a delta so a bill the server
      // rang up in the same second is never clobbered.
      final stockDeltas = await StockSync.pendingDeltas();
      if (!hasRows && stockDeltas.isEmpty) return true;

      final json = await client.pushMirror(
        tables: tables,
        stockDeltas: stockDeltas,
        resetToken: prefs.getString(_resetTokenKey) ?? '',
      );

      if (json['stale'] == true) {
        // The server has been reset and this PC has not caught up yet. Do NOT
        // advance the watermark or commit the deltas: the same rows must be
        // re-sent once the next pull has taught us the new reset stamp. Return
        // true so the catalog pull is not blocked (the stock baseline will be
        // re-anchored to the server's post-reset quantities).
        return true;
      }

      final applied = (json['applied'] as num?)?.toInt();
      final appliedIds = (json['stockApplied'] as List?)
          ?.whereType<String>()
          .toSet();

      // Which stock movements the server confirmed. A newer server names the
      // ids it applied; an older one only reports a count, and re-sending a
      // movement it already applied would double-count stock, so there every
      // sent delta is treated as delivered.
      final Set<String> ackedStock = appliedIds ??
          {for (final d in stockDeltas) d['id'] as String};
      final unackedStock = stockDeltas
          .where((d) => !ackedStock.contains(d['id'] as String))
          .toList();

      final rowsRejected =
          applied != null && sentRows > 0 && applied < sentRows;
      if (rowsRejected || unackedStock.isNotEmpty) {
        _pushRejectStreak++;
        lastError = rowsRejected
            ? 'Sending changes: ${sentRows - applied} of $sentRows row(s) '
                'rejected by the server - retrying'
            : 'Sending changes: ${unackedStock.length} stock movement(s) '
                'rejected by the server - retrying';
        // Keep the watermark and the deltas so the same rows are retried
        // (advancing the watermark here would drop them for good). Normally the
        // catalog pull is also deferred, so a fresh pull cannot overwrite a
        // movement that has not reached the server yet. A rejection that never
        // clears (schema drift) must not freeze prices, stock and images
        // forever, so after a short grace period the catalog refreshes anyway
        // while the rows keep retrying.
        if (_pushRejectStreak <= _maxPushRejectStreak) {
          return false;
        }
        if (ackedStock.isNotEmpty) {
          await StockSync.commitDeltas(
            stockDeltas.where((d) => ackedStock.contains(d['id'] as String)),
          );
        }
        return true;
      }
      _pushRejectStreak = 0;

      // Advance the push watermark using THIS machine's clock, not the
      // server's: the rows being pushed are stamped with the local clock too,
      // so a PC whose clock runs behind the server can no longer silently skip
      // its own new rows (they would sort before a server-based cutoff).
      await prefs.setString(
        _pushWatermarkKey,
        DateTime.now().subtract(_mirrorOverlap).toIso8601String(),
      );
      if (stockDeltas.isNotEmpty) {
        await StockSync.commitDeltas(stockDeltas);
      }
      return true;
    } catch (e) {
      // Retried on the next heartbeat; the rows stay in this database.
      lastError = 'Sending changes failed: $e';
      return false;
    }
  }

  /// Pulls the whole shop's data so this terminal's reports, stock, reload
  /// cards, refunds, repacks, goods received and supplier ledger all match the
  /// server's.
  ///
  /// Without this the terminal only ever knew about what it recorded itself,
  /// which is why its profit report looked empty. Gated behind a revision
  /// check, so an idle link still costs one tiny request every few seconds.
  Future<void> _syncFinancials(PosClient client) async {
    try {
      final prefs = await SharedPreferences.getInstance();

      String? revision;
      try {
        revision = await client.fetchFinancialRevision();
      } catch (_) {
        revision = null; // Older server without the endpoint: pull anyway.
      }

      // The reset stamp leads the revision string ("r<stamp>|..."), so a report
      // reset is visible *before* the pull. That ordering matters: adopting the
      // reset drops the now-meaningless watermark first, so the pull below
      // re-reads the whole bootstrap window. Detecting it only after fetching
      // (as this used to) narrowed the request to a watermark the reset had just
      // invalidated and then marked the shop "in step", permanently losing every
      // bill older than that watermark.
      var resetHere = await _adoptResetIfNeeded(
        prefs,
        _resetTokenFromRevision(revision),
      );

      final last = prefs.getString(_mirrorRevisionKey);
      if (!resetHere &&
          revision != null &&
          revision.isNotEmpty &&
          last == revision) {
        // Confirmed in step with the server: record the check so Settings can
        // show that the money link is alive even when nothing had to move.
        lastFinancialSyncAt = DateTime.now();
        return;
      }

      final sinceRaw = prefs.getString(_mirrorWatermarkKey);
      final since = sinceRaw == null ? null : DateTime.tryParse(sinceRaw);

      var json = await client.fetchFinancialMirror(since);

      // Safety net for a server whose revision string carries no stamp, or a
      // reset that landed while this request was in flight: adopt it and pull
      // the bootstrap window again so nothing older than the watermark is lost.
      if (await _adoptResetIfNeeded(
        prefs,
        json['resetToken'] as String? ?? '',
      )) {
        resetHere = true;
        json = await client.fetchFinancialMirror(null);
      }

      final rawTables = json['tables'];
      // Count only the tables THIS build knows. A newer server (running a build
      // that mirrors, say, products) would otherwise make every row of a table
      // this PC does not know look "rejected", and the revision/watermark would
      // never advance — re-pulling the whole bootstrap window every cycle while
      // the sync is actually working. Unknown tables are ignored by applyMirror
      // anyway.
      final known = DatabaseService.mirrorTableNames;
      final attempted = rawTables is Map
          ? rawTables.entries
              .where((e) => known.contains(e.key))
              .map((e) => e.value)
              .whereType<List>()
              .fold<int>(0, (sum, rows) => sum + rows.length)
          : 0;
      final applied = rawTables is Map
          ? await DatabaseService().applyMirror(
              Map<String, dynamic>.from(rawTables),
            )
          : 0;

      if (attempted > 0 && applied < attempted) {
        lastError = 'Sync: ${attempted - applied} of $attempted row(s) '
            'rejected — retrying (the two PCs may be on different app versions)';
        // The revision and watermark are deliberately LEFT UNCHANGED: rejected
        // rows must be pulled again next cycle. Advancing them here is what
        // used to lose a refund or GRN for good while reporting the sync as
        // done.
        if (applied > 0 || resetHere) {
          financialTick++;
          onFinancialsSynced?.call();
          notifyListeners();
        }
        return;
      }

      final serverNow = DateTime.tryParse(json['serverNow'] as String? ?? '');
      if (serverNow != null) {
        await prefs.setString(
          _mirrorWatermarkKey,
          serverNow.subtract(_mirrorOverlap).toIso8601String(),
        );
      }
      if (revision != null && revision.isNotEmpty) {
        await prefs.setString(_mirrorRevisionKey, revision);
      }
      lastFinancialSyncAt = DateTime.now();

      if (applied > 0 || resetHere) {
        financialTick++;
        onFinancialsSynced?.call();
        notifyListeners();
      }
    } catch (e) {
      // Additive only: a mirror failure must never break the catalog link.
      lastError = 'Financial sync failed: $e';
    }
  }

  /// One-off: forget the mirror watermark and revision the first time a terminal
  /// runs this build, so its next sync pulls the whole bootstrap window.
  ///
  /// Terminals caught by the pre-1.1.32 reset-pull bug kept a revision that said
  /// "in step with the server" while their bill history was missing rows, so no
  /// ordinary incremental sync would ever fetch them again. Clearing the two
  /// markers here forces exactly one full re-pull (a no-op for a healthy
  /// terminal, since mirrored rows are merged by primary key).
  Future<void> _repairMirrorBootstrapOnce() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_mirrorRepairKey) == true) return;
      await prefs.remove(_mirrorWatermarkKey);
      await prefs.remove(_mirrorRevisionKey);
      await prefs.setBool(_mirrorRepairKey, true);
    } catch (_) {
      // A prefs hiccup only means the repair is retried on the next start.
    }
  }

  /// One-off: lets a machine that predates activity-log mirroring pull the
  /// other PC's existing activity rows.
  ///
  /// Runs once per machine and only clears the pull markers — it deletes no
  /// local rows. The next sync re-reads the bootstrap window, and because
  /// mirrored rows are merged by primary key, activity already recorded here is
  /// replaced by itself rather than duplicated.
  Future<void> _repairActivityMirrorOnce() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_activityMirrorRepairKey) == true) return;
      await prefs.remove(_mirrorWatermarkKey);
      await prefs.remove(_mirrorRevisionKey);
      await prefs.setBool(_activityMirrorRepairKey, true);
    } catch (_) {
      // Retried on the next start if prefs is not ready.
    }
  }

  /// Reads the reset stamp out of a revision string (`r<stamp>|...`).
  ///
  /// Returns '' when the server sent no revision (older build) or a revision
  /// without a stamp, so the caller never mistakes "unknown" for "reset".
  String _resetTokenFromRevision(String? revision) {
    if (revision == null || !revision.startsWith('r')) return '';
    final bar = revision.indexOf('|');
    return bar < 0 ? revision.substring(1) : revision.substring(1, bar);
  }

  /// Adopts [token] when it is a reset stamp this terminal has not seen yet.
  ///
  /// Drops the local report history and the pending sale queue, then forgets the
  /// pull watermark so the next pull re-reads the bootstrap window rather than a
  /// window the reset just invalidated. Returns true only when a new stamp was
  /// adopted; an empty or already-known [token] is never a reset.
  Future<bool> _adoptResetIfNeeded(
    SharedPreferences prefs,
    String token,
  ) async {
    if (token.isEmpty || token == (prefs.getString(_resetTokenKey) ?? '')) {
      return false;
    }
    await DatabaseService().clearFinancialHistory();
    await ServerSync.instance.clearPending();
    await prefs.setString(_resetTokenKey, token);
    // Local history was just cleared, so anchor the push watermark on the local
    // clock rather than the server's reset stamp — the next rows this PC records
    // must not be filtered out by clock skew.
    await prefs.setString(
      _pushWatermarkKey,
      DateTime.now().subtract(_mirrorOverlap).toIso8601String(),
    );
    await prefs.remove(_mirrorWatermarkKey);
    return true;
  }

  /// Manual "sync the money now" trigger used by Settings.
  Future<void> syncMoneyNow() async {
    final url = serverUrl;
    if (url == null || mode != NetworkMode.client) return;
    await _syncMoney(PosClient(url));
    notifyListeners();
  }

  /// Wipes the shop's report history — bills, expenses, wastage and reload
  /// cards — on this PC and on the other machine. Products, images, customers
  /// and current stock are deliberately untouched.
  Future<String> resetReports() async {
    try {
      if (mode == NetworkMode.server) {
        final cleared = await DatabaseService().clearFinancialHistory();
        financialTick++;
        onFinancialsSynced?.call();
        notifyListeners();
        return 'Reports cleared: ${cleared['sales']} bill(s), '
            '${cleared['expenses']} expense(s), '
            '${cleared['wastages']} wastage record(s) and '
            '${cleared['reload_cards']} reload card(s) removed. '
            'Items, images and stock were not touched.';
      }

      final url = serverUrl;
      if (url == null) {
        return 'Not connected to the shop server — connect first, then reset.';
      }
      final json = await PosClient(url).resetFinancials();
      final token = json['resetAt'] as String? ?? '';

      // Clear locally straight away, otherwise the next pull would read the
      // server's old rows back in before the reset stamp propagates.
      await DatabaseService().clearFinancialHistory();
      await ServerSync.instance.clearPending();
      final prefs = await SharedPreferences.getInstance();
      if (token.isNotEmpty) {
        await prefs.setString(_resetTokenKey, token);
      }
      // Anchor the push watermark on THIS machine's clock, not the server's
      // reset stamp: rows this PC records next are stamped with the local
      // clock, and a PC running behind the server would otherwise have them
      // filtered out as "older than the reset".
      await prefs.setString(
        _pushWatermarkKey,
        DateTime.now().subtract(_mirrorOverlap).toIso8601String(),
      );
      await prefs.remove(_mirrorWatermarkKey);
      await prefs.remove(_mirrorRevisionKey);
      financialTick++;
      onFinancialsSynced?.call();
      notifyListeners();
      return 'Reports cleared on the server and on this PC '
          '(bills, expenses, wastage and reload cards). '
          'Items, images and stock were not touched.';
    } catch (e) {
      return 'Reset failed: $e';
    }
  }

  /// Basenames of every picture referenced by [products] (a server row may
  /// still hold an absolute path from an older build — we only need the name).
  /// Picture names this machine should have cached, read from the *local*
  /// product table. Used by the "nothing changed" sync path, where the network
  /// catalog is deliberately not re-downloaded.
  Future<Set<String>> _localImageNames() async {
    final cached = _localImageNamesCache;
    final cachedAt = _localImageNamesCachedAt;
    if (cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < _localImageNamesTtl) {
      return cached;
    }
    Set<String> names = const <String>{};
    try {
      final products = await DatabaseService().getAllProducts();
      names = _imageNamesFrom(products.map((e) => e.toMap()).toList());
    } catch (_) {
      // Fall back to the recorded list below.
    }
    if (names.isEmpty) {
      // Recorded during the last full pull; keeps image healing working even if
      // the local database cannot be read right now.
      try {
        final prefs = await SharedPreferences.getInstance();
        names =
            (prefs.getStringList(_expectedImagesKey) ?? const <String>[])
                .toSet();
      } catch (_) {
        names = const <String>{};
      }
    }
    _localImageNamesCache = names;
    _localImageNamesCachedAt = DateTime.now();
    return names;
  }

  Set<String> _imageNamesFrom(List<Map<String, dynamic>> products) {
    final wanted = <String>{};
    for (final prod in products) {
      final raw = prod['imagePath'] as String?;
      if (raw == null || raw.isEmpty) continue;
      final name = raw.split(RegExp(r'[/\\]')).last;
      if (name.isNotEmpty && !name.startsWith('.')) {
        wanted.add(name);
      }
    }
    return wanted;
  }

  /// Downloads the product images in [names] that are missing on this machine
  /// into the local `product_images` folder. Each picture is fetched once and
  /// then served from the local cache, so WiFi usage stays minimal.
  /// Returns how many files were actually downloaded.
  Future<int> _syncImages(PosClient client, Set<String> wanted) async {
    if (wanted.isEmpty) return 0;

    final dir = ProductImageStore.directory();
    try {
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
    } catch (_) {
      return 0;
    }

    var downloaded = 0;
    for (final name in wanted) {
      // Already cached locally → skip the download entirely.
      if (ProductImageStore.resolve(name) != null) continue;
      try {
        final bytes = await client.downloadImage(name);
        final target = File('${dir.path}${Platform.pathSeparator}$name');
        await target.writeAsBytes(bytes);
        downloaded++;
      } catch (_) {
        // Image missing or transient network issue: keep the placeholder and
        // retry on the next catalog refresh.
      }
    }
    return downloaded;
  }

  /// Uploads pictures this PC holds but the server does not.
  ///
  /// Images have always travelled server → terminal, so a photo attached to a
  /// product at a counter PC (or the office laptop) never reached the POS
  /// machine — the item synced, its picture stayed behind as a grey
  /// placeholder. This is the missing return path: after a push, any local
  /// picture the server has not got is sent up, and from there it serves to
  /// every terminal like one added on the server itself.
  ///
  /// Cheap by construction: a file is remembered in [_uploadedImagesKey] once
  /// the server confirms it, so with nothing new to send this costs no request
  /// at all; only a genuinely new picture triggers the small name-list call.
  /// The list is still re-verified every [_imagesReverifyInterval], so a server
  /// that lost files (an older restore) self-heals.
  Future<void> _uploadLocalImages(PosClient client) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final uploaded =
          (prefs.getStringList(_uploadedImagesKey) ?? const <String>[]).toSet();

      final mine = await _localImageNames();
      if (mine.isEmpty) return;
      final pending = mine.where((n) => !uploaded.contains(n)).toList();

      final lastCheck = prefs.getInt(_uploadedImagesCheckedAtKey) ?? 0;
      final dueForCheck =
          DateTime.now().millisecondsSinceEpoch - lastCheck >
              _imagesReverifyInterval.inMilliseconds;
      // Nothing new and not yet due to re-verify → no request at all.
      if (pending.isEmpty && !dueForCheck) return;

      // Ask what the server already holds, so a picture handed down to this PC
      // during the catalog pull is never echoed straight back up.
      final onServer = await client.fetchImageNames();

      var changed = false;
      // On a due re-check, look at *every* local picture, not just the ones not
      // already marked: that is what re-uploads a file the server has lost.
      final toCheck = dueForCheck ? mine.toList() : pending;
      for (final name in toCheck) {
        if (onServer.contains(name)) {
          if (uploaded.add(name)) changed = true;
          continue;
        }
        final absolute = ProductImageStore.resolve(name);
        if (absolute == null) continue; // Nothing to send; retry next cycle.
        try {
          final bytes = await File(absolute).readAsBytes();
          await client.uploadImage(name, bytes);
          uploaded.add(name);
          onServer.add(name);
          changed = true;
        } catch (_) {
          // Transient: leave it pending and retry on the next heartbeat.
        }
      }

      if (changed) {
        await prefs.setStringList(_uploadedImagesKey, uploaded.toList());
      }
      // Only stamp the check once the answer was actually received.
      await prefs.setInt(
        _uploadedImagesCheckedAtKey,
        DateTime.now().millisecondsSinceEpoch,
      );
      // No repaint is needed here: the picture was already visible on this PC,
      // and the terminals that were missing it pick it up on their next
      // catalog refresh now that the server can serve it.
    } catch (_) {
      // Best-effort: the product row itself has already synced.
    }
  }

  /// Sends the item details edited on this PC up to the host.
  ///
  /// The mirror never ships a product row that is merely *changed* (its clock
  /// is `createdAt`, so only a brand-new item travels), which is deliberate —
  /// every sale bumps `updatedAt`, and clocking on that would re-ship the whole
  /// best-seller list every ten seconds. But it also meant a photo, price or
  /// name corrected on this PC stayed on this PC for ever. This queue is the
  /// narrow door for exactly those edits: the host merges them (stock is never
  /// taken from the payload) and its catalogue fingerprint then changes, so
  /// every terminal — this one included — re-pulls within a couple of seconds.
  Future<void> _pushCatalogEdits(PosClient client) async {
    try {
      final db = DatabaseService();
      final ids = await db.pendingCatalogProductEdits();
      if (ids.isEmpty) return;
      final rows = await db.productRowsByIds(ids);
      if (rows.isEmpty) {
        // The items are gone here (deleted before the push landed): nothing
        // left to send, so stop carrying the ids.
        await db.clearCatalogProductEdits(ids);
        return;
      }
      final applied = await client.pushCatalogEdits(rows);
      if (applied < 0) {
        // Older host with no such endpoint: it will never take them, and
        // retrying for ever would only waste WiFi. The photo still travels on
        // its own through [_uploadLocalImages].
        await db.clearCatalogProductEdits(ids);
        return;
      }
      // Only once the host has confirmed. A failed push keeps the queue intact
      // so the next heartbeat retries.
      await db.clearCatalogProductEdits(ids);
    } catch (_) {
      // Transient: the edits stay queued and go out on the next heartbeat.
    }
  }

  Future<void> _pingConnectedServer() async {
    final url = serverUrl;
    if (url == null) {
      connectState = ClientConnectState.offline;
      notifyListeners();
      return;
    }
    try {
      final health = await PosClient(url).fetchHealth();
      if (health.$1 != serverName) {
        serverName = health.$1;
      }
      lastError = '';
    } catch (_) {
      // Server went away (admin PC off / WiFi dropped). Keep the last known
      // url so we can quietly come back when the server returns.
      connectState = ClientConnectState.offline;
      ServerSync.instance.clearConnection();
      notifyListeners();
    }
  }

  Future<void> _retryDiscovery() async {
    // Plain HTTP probe of the saved address — the path that actually works on
    // locked-down networks, so it runs every time alongside the UDP attempts.
    await _tryHttpFallback();

    if (_settings.useAutoDiscovery) {
      // Probe the group again.
      for (final pos in _discovery.servers) {
        unawaited(_tryConnectTo(pos));
      }
    }
    if (_settings.serverIpFallback.trim().isNotEmpty) {
      final (host, port) =
          _parseFallback(_settings.serverIpFallback.trim());
      final pos = await _discovery.probeFallback(
        host,
        port ?? _settings.networkPort,
      );
      if (pos != null) {
        unawaited(_tryConnectTo(pos));
      }
    }
  }

  /// Manual "find server now" action from the settings screen.
  Future<void> reconnectNow() async {
    if (mode != NetworkMode.client) {
      return;
    }
    connectState = ClientConnectState.connecting;
    notifyListeners();
    await _retryDiscovery();
    if (connectState == ClientConnectState.connecting) {
      await Future<void>.delayed(const Duration(seconds: 2));
      if (connectState == ClientConnectState.connecting) {
        connectState = ClientConnectState.offline;
        lastError = 'No server answered on this network';
      }
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _pingTimer?.cancel();
    _catalogRefreshTimer?.cancel();
    _localSyncDebounce?.cancel();
    ServerSync.instance.onLocalDataChanged = null;
    ServerSync.instance.clearConnection();
    _discovery.stop();
    _server.stop();
    super.dispose();
  }
}