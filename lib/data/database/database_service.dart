import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:path/path.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../../core/utils/password_hasher.dart';
import '../models/activity_log.dart';
import '../models/cart_item.dart';
import '../models/category.dart';
import '../models/customer.dart';
import '../models/expense.dart';
import '../models/goods_received_note.dart';
import '../models/product.dart';
import '../models/product_batch.dart';
import '../models/production.dart';
import '../models/purchase_order.dart';
import '../models/recipe.dart';
import '../models/refund_return.dart';
import '../models/reload_card.dart';
import '../models/sale.dart';
import '../models/shopping_bag.dart';
import '../models/shop_settings.dart';
import '../models/supplier.dart';
import '../models/supplier_payment.dart';
import '../models/supplier_return.dart';
import '../models/user.dart';
import '../models/wastage.dart';
import '../services/auth_service.dart';
import '../services/backup_service.dart';

part 'repack_crud.dart';
part 'repack_production.dart';

class DatabaseService {
  factory DatabaseService() => _instance;

  DatabaseService._internal();
  static final DatabaseService _instance = DatabaseService._internal();
  static Database? _database;

  /// In-flight first open. `_database ??= await _initDB()` is not atomic across
  /// the await: two of the concurrent startup callers (background services and
  /// the first login query) each used to open the file separately, which runs
  /// the pending-restore/legacy-inherit logic twice and can surface as
  /// "database is locked".
  static Future<Database>? _opening;

  Future<Database> get database {
    final open = _database;
    if (open != null) return Future<Database>.value(open);
    return _opening ??= _initDB().then((db) {
      _database = db;
      return db;
    });
  }

  /// Test-only: points the service at an already-open database (an in-memory
  /// one in tests) and ensures the real schema exists on it, so the LAN mirror
  /// rules can be exercised without touching the live shop database.
  Future<void> debugUseDatabase(Database db) async {
    _database = db;
    _opening = null;
    await _createTables(db, 1);
  }

  /// Test-only: forgets the injected database so the next call re-opens the
  /// real one.
  void debugResetDatabase() {
    _database = null;
    _opening = null;
  }

  Future<Database> _initDB() async {
    // Use sqflite_ffi for Windows
    final databaseFactory = databaseFactoryFfi;
    final path = await getDatabasePath();
    // A restore downloaded from GitHub is swapped in here, before the database
    // is opened, so the file is never replaced underneath a live connection.
    await _applyPendingRestore(path);

    return databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: _createTables,
        onUpgrade: (db, oldVersion, newVersion) async {},
        onOpen: _onDatabaseOpen,
        onConfigure: (db) async {
          // WAL lets the screens keep *reading* while the background backup is
          // writing a snapshot, and the busy timeout makes a brief overlap wait
          // instead of failing. Without these, the once-a-day backup running at
          // launch could hold the file long enough that the login query (and
          // then the dashboard) appeared frozen — the shop's "first open of the
          // new day does nothing" fault.
          try {
            await db.rawQuery('PRAGMA journal_mode=WAL');
          } catch (_) {}
          try {
            await db.execute('PRAGMA busy_timeout=8000');
          } catch (_) {}
          try {
            await db.execute('PRAGMA synchronous=NORMAL');
          } catch (_) {}
        },
        readOnly: false,
      ),
    );
  }

  /// Applies a restore staged by `BackupService.stageRestoreFromGithub`, if one
  /// is pending. The current database is always kept as
  /// `<db>.pre-restore-<timestamp>` so a mistaken restore can be undone. A
  /// staging file older than the allowed window is discarded, so an abandoned
  /// restore can never roll back newer sales days later.
  Future<void> _applyPendingRestore(String livePath) async {
    try {
      final dir = _stableDataDirectory();
      final staged = <File>[];
      for (final f in dir.listSync().whereType<File>()) {
        final name = basename(f.path);
        if (name.startsWith(BackupService.pendingRestorePrefix) &&
            name.endsWith('.db')) {
          staged.add(f);
        }
      }
      if (staged.isEmpty) return;

      // Newest wins; anything else is dead weight.
      staged.sort((a, b) => a.path.compareTo(b.path));
      final newest = staged.removeLast();
      for (final extra in staged) {
        try {
          extra.deleteSync();
        } catch (_) {}
      }

      final stampText = basenameWithoutExtension(newest.path)
          .substring(BackupService.pendingRestorePrefix.length);
      final stagedAt = int.tryParse(stampText) ?? 0;
      final age = DateTime.now().millisecondsSinceEpoch - stagedAt;
      if (stagedAt == 0 ||
          age > BackupService.pendingRestoreMaxAge.inMilliseconds) {
        try {
          newest.deleteSync();
        } catch (_) {}
        return;
      }

      // Never overwrite the live database with a corrupt file.
      if (!await BackupService().isValidDatabaseCopy(newest.path)) {
        try {
          newest.deleteSync();
        } catch (_) {}
        return;
      }

      final live = File(livePath);
      if (live.existsSync()) {
        try {
          live.copySync(
              '$livePath.pre-restore-${_restoreStamp(DateTime.now())}');
        } catch (_) {}
      }

      // Remove WAL sidecars left by the old database before swapping, so they
      // can never be replayed against the new file.
      for (final ext in ['.db-wal', '.db-shm']) {
        final sidecar = File('$livePath$ext');
        try {
          if (sidecar.existsSync()) sidecar.deleteSync();
        } catch (_) {}
      }

      newest.copySync(livePath);
      try {
        newest.deleteSync();
      } catch (_) {}

      developer.log(
        'Restored database from the staged GitHub backup.',
        name: 'DatabaseService',
      );
    } catch (e) {
      developer.log('Pending restore failed: $e', name: 'DatabaseService');
    }
  }

  String _restoreStamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}-'
        '${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }

  Future<String> getDatabasePath() async {
    // Use a stable location that does not depend on the working directory.
    // The old behaviour put the database under "<cwd>/.dart_tool/..." which
    // produced a DIFFERENT database depending on whether the app was launched
    // via "flutter run" or the built .exe (causing missing data and broken
    // logins when the copies diverged).
    final stablePath =
        join(_stableDataDirectory().path, 'randil_grocery_pos.db');

    final stableFile = File(stablePath);
    if (!stableFile.existsSync()) {
      // First run on the new path: inherit the data already saved by an older
      // build so nothing is lost.
      final legacy = _findLargestLegacyDatabase();
      if (legacy != null) {
        try {
          await File(legacy).copy(stablePath);
          developer.log(
            'Inherited database from legacy location: $legacy',
            name: 'DatabaseService',
          );
        } catch (e) {
          developer.log(
            'Failed to inherit legacy database: $e',
            name: 'DatabaseService',
          );
        }
      }
    }
    return stablePath;
  }

  /// Location where plain .db snapshots of the live database are kept.
  /// These are what get pushed to GitHub and uploaded to Google Drive.
  Directory snapshotsDirectory() {
    final dir = Directory(join(_stableDataDirectory().path, 'backups'));
    try {
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
    } catch (_) {}
    return dir;
  }

  /// Plain copy of the live database, saved so every change is kept on the
  /// local machine immediately. Returns the snapshot path or null on failure.
  Future<String?> createDbSnapshot() async {
    try {
      final livePath = await getDatabasePath();
      final liveFile = File(livePath);
      if (!liveFile.existsSync()) return null;

      final dir = snapshotsDirectory();
      final stamp = _timestampForFile(DateTime.now());
      final snapshotPath = join(dir.path, 'randil_grocery_pos_$stamp.db');

      final tmp = '$snapshotPath.tmp';
      await liveFile.copy(tmp);
      await File(tmp).rename(snapshotPath);
      _pruneFiles(dir, keep: 60, prefix: 'randil_grocery_pos_');
      return snapshotPath;
    } catch (e) {
      developer.log('createDbSnapshot failed: $e', name: 'DatabaseService');
      return null;
    }
  }

  /// All local snapshots, newest first.
  Future<List<File>> listDbSnapshots() async {
    final dir = snapshotsDirectory();
    final files = (dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.db'))
        .toList())
      ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
    return files;
  }

  static String _timestampForFile(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}_'
        '${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }

  static void _pruneFiles(Directory dir, {required int keep, String? prefix}) {
    try {
      final files = (dir
          .listSync()
          .whereType<File>()
          .where((f) => prefix == null || f.path.contains(prefix))
          .toList())
        ..sort(
            (a, b) => a.statSync().modified.compareTo(b.statSync().modified));
      while (files.length > keep) {
        files.removeAt(0).deleteSync();
      }
    } catch (_) {}
  }

  Directory _stableDataDirectory() {
    final localAppData = Platform.environment['LOCALAPPDATA']?.trim();
    final base = (localAppData == null || localAppData.isEmpty)
        ? Directory.systemTemp.path
        : localAppData;
    final dir = Directory(join(base, 'RandilGroceryPOS'));
    try {
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
    } catch (_) {}
    return dir;
  }

  /// Legacy locations used by older builds (database lived next to the
  /// executable / cwd). Largest file wins so the copy with the most data is
  /// inherited. Only relevant on machines that had an older build.
  String? _findLargestLegacyDatabase() {
    const fileName = 'randil_grocery_pos.db';
    final candidates = <String>[
      join(
        Directory.current.path,
        '.dart_tool',
        'sqflite_common_ffi',
        'databases',
        fileName,
      ),
      join(r'D:\Randil Grocery POS', '.dart_tool', 'sqflite_common_ffi',
          'databases', fileName),
      join(r'D:\Randil Grocery POS', 'build', 'windows', 'x64', 'runner',
          'Release', '.dart_tool', 'sqflite_common_ffi', 'databases', fileName),
    ];
    String? best;
    var bestSize = -1;
    for (final candidate in candidates) {
      final file = File(candidate);
      if (!file.existsSync()) {
        continue;
      }
      final size = file.lengthSync();
      if (size > bestSize) {
        best = candidate;
        bestSize = size;
      }
    }
    return best;
  }

  Future<void> _onDatabaseOpen(Database db) async {
    // Ensure all tables exist
    await _createTables(db, 1);
    // Seed / repair the built-in accounts on every open so the standard
    // logins (admin/801021, cashier/1234) always work.
    await _ensureStandardAccounts(db);
  }

  /// Repairs the two built-in accounts so the standard logins always work:
  ///   admin  / 801021 (Administrator)
  ///   cashier / 1234  (Cashier)
  ///
  /// Missing accounts are created. Passwords are reset to the defaults once
  /// (guarded by a flag in SharedPreferences) so databases written by older
  /// versions whose hashes no longer verify get fixed, without overwriting a
  /// password the owner deliberately changed afterwards.
  Future<void> _ensureStandardAccounts(Database db) async {
    final prefs = await SharedPreferences.getInstance();
    const marker = 'standard_accounts_repaired_v1';
    final forceRepair = !(prefs.getBool(marker) ?? false);

    // The owner's admin password was changed to 801021. A shop that has
    // already run the app carries the repair flag from before, so it needs a
    // one-time flag of its own to move the admin password over - otherwise
    // the old password would keep working on that machine for ever. The
    // cashier's password is deliberately left alone here.
    const adminPasswordMarker = 'admin_password_801021_v1';
    final forceAdminPassword = !(prefs.getBool(adminPasswordMarker) ?? false);

    await _ensureAccount(
      db,
      username: 'admin',
      password: '801021',
      role: 'admin',
      fullName: 'Administrator',
      forceRepair: forceRepair || forceAdminPassword,
    );
    await _ensureAccount(
      db,
      username: 'cashier',
      password: '1234',
      role: 'cashier',
      fullName: 'Cashier',
      forceRepair: forceRepair,
    );

    if (forceRepair) {
      await prefs.setBool(marker, true);
    }
    if (forceAdminPassword) {
      await prefs.setBool(adminPasswordMarker, true);
    }
  }

  Future<void> _ensureAccount(
    Database db, {
    required String username,
    required String password,
    required String role,
    required String fullName,
    required bool forceRepair,
  }) async {
    try {
      final rows = await db.query(
        'users',
        where: 'username = ?',
        whereArgs: [username],
      );
      if (rows.isEmpty) {
        await db.insert('users', {
          'id': const Uuid().v4(),
          'username': username,
          'password': PasswordHasher.hash(password),
          'role': role,
          'fullName': fullName,
          'createdAt': DateTime.now().toIso8601String(),
          'isActive': 1,
        });
        return;
      }
      if (!forceRepair) {
        return;
      }
      final stored = rows.first['password'] as String? ?? '';
      if (!PasswordHasher.verify(password, stored)) {
        await db.update(
          'users',
          {'password': PasswordHasher.hash(password)},
          where: 'username = ?',
          whereArgs: [username],
        );
        developer.log(
          'Reset default password for $username',
          name: 'DatabaseService',
        );
      }
    } catch (e) {
      developer.log(
        'Account ensure error ($username): $e',
        name: 'DatabaseService',
      );
    }
  }

  Future<void> _createTables(Database db, int version) async {
    // Users Table
    final userTableExists = await _tableExists(db, 'users');
    if (!userTableExists) {
      await db.execute('''
        CREATE TABLE users (
          id TEXT PRIMARY KEY,
          username TEXT UNIQUE NOT NULL,
          password TEXT NOT NULL,
          role TEXT NOT NULL,
          fullName TEXT NOT NULL,
          createdAt TEXT NOT NULL,
          isActive INTEGER NOT NULL DEFAULT 1
        )
      ''');
    }

    // Categories Table (NEW)
    final categoriesTableExists = await _tableExists(db, 'categories');
    if (!categoriesTableExists) {
      await db.execute('''
        CREATE TABLE categories (
          id TEXT PRIMARY KEY,
          name TEXT UNIQUE NOT NULL,
          description TEXT,
          createdAt TEXT NOT NULL,
          updatedAt TEXT NOT NULL
        )
      ''');
    }

    // Products Table
    final productTableExists = await _tableExists(db, 'products');
    if (!productTableExists) {
      await db.execute('''
        CREATE TABLE products (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          barcode TEXT UNIQUE NOT NULL,
          categoryId TEXT NOT NULL,
          buyingPrice REAL NOT NULL,
          sellingPrice REAL NOT NULL,
          quantity REAL NOT NULL,
          expiryDate TEXT,
          supplierId TEXT,
          reorderLevel INTEGER,
          imagePath TEXT,
          soldByWeight INTEGER NOT NULL DEFAULT 0,
          piecesPerBox INTEGER NOT NULL DEFAULT 1,
          singlePrice REAL NOT NULL DEFAULT 0,
          createdAt TEXT NOT NULL,
          updatedAt TEXT NOT NULL,
          catalogUpdatedAt TEXT,
          FOREIGN KEY (categoryId) REFERENCES categories(id)
        )
      ''');
    } else {
      // Migration: Check if imagePath column exists
      try {
        final columns = await db.rawQuery('PRAGMA table_info(products)');
        final hasImagePath = columns.any((col) => col['name'] == 'imagePath');
        if (!hasImagePath) {
          await db.execute('ALTER TABLE products ADD COLUMN imagePath TEXT');
        }
      } catch (e) {
        developer.log('Migration error: $e', name: 'DatabaseService');
      }

      // Migration: Update category column to categoryId if it doesn't exist
      try {
        await db.execute('ALTER TABLE products ADD COLUMN categoryId TEXT');
      } catch (e) {
        // Column already exists
      }
      try {
        await db.execute('ALTER TABLE products ADD COLUMN supplierId TEXT');
      } catch (e) {
        // Column already exists
      }
      try {
        await db
            .execute('ALTER TABLE products ADD COLUMN reorderLevel INTEGER');
      } catch (e) {
        // Column already exists
      }
      try {
        await db.execute(
          'ALTER TABLE products ADD COLUMN soldByWeight INTEGER NOT NULL DEFAULT 0',
        );
      } catch (e) {
        // Column already exists
      }
      try {
        await db.execute(
          'ALTER TABLE products ADD COLUMN piecesPerBox INTEGER NOT NULL DEFAULT 1',
        );
      } catch (e) {
        // Column already exists
      }
      try {
        await db.execute(
          'ALTER TABLE products ADD COLUMN singlePrice REAL NOT NULL DEFAULT 0',
        );
      } catch (e) {
        // Column already exists
      }
      // Migration: catalogue edits need a stamp of their own. `updatedAt` moves
      // on every sale (it is the row's general "touched" time), so an item
      // edited on another PC could look older than the host's copy and its new
      // photo, price or name would be silently dropped. See
      // [Product.catalogUpdatedAt].
      try {
        await db
            .execute('ALTER TABLE products ADD COLUMN catalogUpdatedAt TEXT');
      } catch (e) {
        // Column already exists
      }
    }

    // Deletion tombstones.
    //
    // The mirror only knows how to copy rows (insert-or-replace by primary
    // key), so deleting a product on one PC used to leave it sitting on the
    // other one forever — there is no row left to travel. [deleteProduct] and
    // [deleteCategory] therefore record a one-line tombstone here naming the
    // table and row they removed, and [applyMirror] replays it on the other
    // machine. Small, additive and created on demand, so an existing shop
    // database picks it up on first launch after the upgrade.
    final deletionsTableExists = await _tableExists(db, 'mirror_deletions');
    if (!deletionsTableExists) {
      await db.execute('''
        CREATE TABLE mirror_deletions (
          id TEXT PRIMARY KEY,
          tableName TEXT NOT NULL,
          targetId TEXT NOT NULL,
          deletedAt TEXT NOT NULL
        )
      ''');
    }

    // Sales Table
    final salesTableExists = await _tableExists(db, 'sales');
    if (!salesTableExists) {
      await db.execute('''
        CREATE TABLE sales (
          id TEXT PRIMARY KEY,
          invoiceNumber TEXT,
          cashierId TEXT NOT NULL,
          cashierName TEXT NOT NULL,
          items TEXT NOT NULL,
          subtotal REAL NOT NULL,
          totalDiscount REAL NOT NULL,
          totalAmount REAL NOT NULL,
          amountReceived REAL NOT NULL,
          balance REAL NOT NULL,
          paymentMethod TEXT NOT NULL,
          saleDate TEXT NOT NULL,
          notes TEXT,
          customerName TEXT,
          customerPhone TEXT,
          cashAmount REAL NOT NULL DEFAULT 0,
          cardAmount REAL NOT NULL DEFAULT 0,
          FOREIGN KEY (cashierId) REFERENCES users(id)
        )
      ''');
    } else {
      // Migration: add the numeric invoice number column for older databases.
      try {
        final columns = await db.rawQuery('PRAGMA table_info(sales)');
        final names = columns.map((col) => col['name'] as String).toSet();
        if (!names.contains('invoiceNumber')) {
          await db.execute('ALTER TABLE sales ADD COLUMN invoiceNumber TEXT');
        }
        if (!names.contains('customerName')) {
          await db.execute('ALTER TABLE sales ADD COLUMN customerName TEXT');
        }
        if (!names.contains('customerPhone')) {
          await db.execute('ALTER TABLE sales ADD COLUMN customerPhone TEXT');
        }
        if (!names.contains('cashAmount')) {
          await db.execute(
              'ALTER TABLE sales ADD COLUMN cashAmount REAL NOT NULL DEFAULT 0');
        }
        if (!names.contains('cardAmount')) {
          await db.execute(
              'ALTER TABLE sales ADD COLUMN cardAmount REAL NOT NULL DEFAULT 0');
        }
      } catch (e) {
        developer.log('Sales migration error: $e', name: 'DatabaseService');
      }
    }

    // Counters Table (used for invoice numbering)
    final countersTableExists = await _tableExists(db, 'counters');
    if (!countersTableExists) {
      await db.execute('''
        CREATE TABLE counters (
          name TEXT PRIMARY KEY,
          value INTEGER NOT NULL
        )
      ''');
      await db.insert('counters', {'name': 'sale_invoice', 'value': 0});
    }

    // Stock History Table
    final historyTableExists = await _tableExists(db, 'stock_history');
    if (!historyTableExists) {
      await db.execute('''
        CREATE TABLE stock_history (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          productId TEXT NOT NULL,
          productName TEXT NOT NULL,
          quantityChanged REAL NOT NULL,
          reason TEXT NOT NULL,
          createdAt TEXT NOT NULL,
          FOREIGN KEY (productId) REFERENCES products(id)
        )
      ''');
    }

    // Activity Log Table.
    //
    // Who did what, when, and on which record — across inventory edits, goods
    // received, reload changes and bill actions. The cashier can read it so a
    // stock change is always traceable to a person and a time. Purely additive:
    // an older database picks the table up on first launch after the upgrade.
    final activityTableExists = await _tableExists(db, 'activity_log');
    if (!activityTableExists) {
      await db.execute('''
        CREATE TABLE activity_log (
          id TEXT PRIMARY KEY,
          createdAt TEXT NOT NULL,
          userId TEXT NOT NULL DEFAULT '',
          userName TEXT NOT NULL DEFAULT '',
          userRole TEXT NOT NULL DEFAULT '',
          category TEXT NOT NULL DEFAULT '',
          action TEXT NOT NULL DEFAULT '',
          entityType TEXT NOT NULL DEFAULT '',
          entityId TEXT NOT NULL DEFAULT '',
          entityName TEXT NOT NULL DEFAULT '',
          detail TEXT NOT NULL DEFAULT '',
          oldValue TEXT NOT NULL DEFAULT '',
          newValue TEXT NOT NULL DEFAULT ''
        )
      ''');
    }

    // Customers Table
    final customerTableExists = await _tableExists(db, 'customers');
    if (!customerTableExists) {
      await db.execute('''
        CREATE TABLE customers (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          phone TEXT UNIQUE NOT NULL,
          email TEXT NOT NULL,
          address TEXT,
          totalSpent REAL NOT NULL DEFAULT 0,
          totalTransactions INTEGER NOT NULL DEFAULT 0,
          createdAt TEXT NOT NULL,
          lastPurchaseDate TEXT NOT NULL,
          isActive INTEGER NOT NULL DEFAULT 1
        )
      ''');
    }
    // Migration: customers.updatedAt powers the LAN mirror so an edited contact
    // reaches the other PC. Backfill from the closest date we already have.
    try {
      final columns = await db.rawQuery('PRAGMA table_info(customers)');
      final hasUpdatedAt = columns.any((col) => col['name'] == 'updatedAt');
      if (!hasUpdatedAt) {
        await db.execute(
          "ALTER TABLE customers ADD COLUMN updatedAt TEXT NOT NULL DEFAULT ''",
        );
        await db.execute(
          "UPDATE customers SET updatedAt = "
          "CASE WHEN lastPurchaseDate IS NOT NULL AND lastPurchaseDate != '' "
          "THEN lastPurchaseDate ELSE createdAt END",
        );
      }
    } catch (e) {
      developer.log('Customer migration error: $e', name: 'DatabaseService');
    }
    // NOTE: legacy creditBalance/loyaltyPoints columns on old databases are
    // intentionally left in place and ignored (feature removed).

    // Suppliers Table (NEW)
    final suppliersTableExists = await _tableExists(db, 'suppliers');
    if (!suppliersTableExists) {
      await db.execute('''
        CREATE TABLE suppliers (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          contactPerson TEXT NOT NULL,
          phone TEXT NOT NULL,
          email TEXT NOT NULL,
          address TEXT NOT NULL,
          paymentTerms TEXT NOT NULL,
          creditLimit REAL,
          currentBalance REAL NOT NULL DEFAULT 0,
          isActive INTEGER NOT NULL DEFAULT 1,
          createdAt TEXT NOT NULL,
          updatedAt TEXT NOT NULL
        )
      ''');
    }

    // Product Batches Table (NEW)
    final batchesTableExists = await _tableExists(db, 'product_batches');
    if (!batchesTableExists) {
      await db.execute('''
        CREATE TABLE product_batches (
          id TEXT PRIMARY KEY,
          productId TEXT NOT NULL,
          batchNumber TEXT NOT NULL,
          price REAL NOT NULL,
          sellingPrice REAL NOT NULL DEFAULT 0,
          expiryDate TEXT,
          quantity REAL NOT NULL,
          initialQuantity REAL NOT NULL DEFAULT 0,
          receivedDate TEXT NOT NULL,
          supplierId TEXT NOT NULL,
          notes TEXT,
          createdAt TEXT NOT NULL,
          updatedAt TEXT,
          FOREIGN KEY (productId) REFERENCES products(id),
          FOREIGN KEY (supplierId) REFERENCES suppliers(id),
          UNIQUE(productId, batchNumber)
        )
      ''');
    } else {
      // Migration: batches now carry their own retail (selling) price so each
      // delivery can be sold at the price agreed for that stock.
      try {
        final columns = await db.rawQuery('PRAGMA table_info(product_batches)');
        final names = columns.map((col) => col['name'] as String).toSet();
        if (!names.contains('sellingPrice')) {
          await db.execute(
            'ALTER TABLE product_batches ADD COLUMN sellingPrice REAL NOT NULL DEFAULT 0',
          );
        }
        if (!names.contains('initialQuantity')) {
          await db.execute(
            'ALTER TABLE product_batches ADD COLUMN initialQuantity REAL NOT NULL DEFAULT 0',
          );
          // Existing rows only tracked remaining stock; treat it as the
          // received quantity so bought/used reporting still makes sense.
          await db.execute(
            'UPDATE product_batches SET initialQuantity = quantity WHERE initialQuantity = 0',
          );
        }
        if (!names.contains('updatedAt')) {
          // In-place edits (an expiry date corrected later) bump this stamp so
          // the LAN mirror clock moves and the other PC sees the change.
          await db.execute(
            'ALTER TABLE product_batches ADD COLUMN updatedAt TEXT',
          );
        }
      } catch (e) {
        developer.log('Batch migration error: $e', name: 'DatabaseService');
      }
    }

    // Goods Received Notes Table (NEW)
    final grnTableExists = await _tableExists(db, 'goods_received_notes');
    if (!grnTableExists) {
      await db.execute('''
        CREATE TABLE goods_received_notes (
          id TEXT PRIMARY KEY,
          grnNumber TEXT UNIQUE NOT NULL,
          supplierId TEXT NOT NULL,
          supplierName TEXT NOT NULL,
          items TEXT NOT NULL,
          total REAL NOT NULL,
          receivedBy TEXT NOT NULL DEFAULT '',
          notes TEXT NOT NULL DEFAULT '',
          receivedDate TEXT NOT NULL,
          createdAt TEXT NOT NULL
        )
      ''');
    }

    // Refund/Return Table (NEW)
    final refundsTableExists = await _tableExists(db, 'refund_returns');
    if (!refundsTableExists) {
      await db.execute('''
        CREATE TABLE refund_returns (
          id TEXT PRIMARY KEY,
          originalSaleId TEXT NOT NULL,
          invoiceNumber TEXT NOT NULL DEFAULT '',
          items TEXT NOT NULL,
          totalRefundAmount REAL NOT NULL,
          refundMethod TEXT NOT NULL,
          status TEXT NOT NULL,
          notes TEXT,
          processedBy TEXT,
          requesterId TEXT NOT NULL DEFAULT '',
          requesterName TEXT NOT NULL DEFAULT '',
          requestDate TEXT NOT NULL,
          processedDate TEXT,
          createdAt TEXT NOT NULL,
          FOREIGN KEY (originalSaleId) REFERENCES sales(id)
        )
      ''');
    } else {
      try {
        final columns = await db.rawQuery('PRAGMA table_info(refund_returns)');
        final names = columns.map((col) => col['name'] as String).toSet();

        if (!names.contains('requesterId')) {
          await db.execute(
            "ALTER TABLE refund_returns ADD COLUMN requesterId TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('requesterName')) {
          await db.execute(
            "ALTER TABLE refund_returns ADD COLUMN requesterName TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('invoiceNumber')) {
          await db.execute(
            "ALTER TABLE refund_returns ADD COLUMN invoiceNumber TEXT NOT NULL DEFAULT ''",
          );
        }
      } catch (e) {
        developer.log('Refund migration error: $e', name: 'DatabaseService');
      }
    }

    // Purchase Orders Table (NEW)
    final purchaseOrderTableExists = await _tableExists(db, 'purchase_orders');
    if (!purchaseOrderTableExists) {
      await db.execute('''
        CREATE TABLE purchase_orders (
          id TEXT PRIMARY KEY,
          orderNumber TEXT UNIQUE NOT NULL,
          supplierId TEXT NOT NULL,
          supplierName TEXT NOT NULL,
          items TEXT NOT NULL,
          subtotal REAL NOT NULL,
          total REAL NOT NULL,
          status TEXT NOT NULL,
          notes TEXT NOT NULL DEFAULT '',
          orderDate TEXT NOT NULL,
          receivedDate TEXT,
          createdAt TEXT NOT NULL DEFAULT '',
          FOREIGN KEY (supplierId) REFERENCES suppliers(id)
        )
      ''');
    } else {
      // Migration: `createdAt` is when the order was entered (the user may
      // back-date orderDate or the receiving screen may stamp a midnight
      // receivedDate). The mirror clock is the latest of these, so an order
      // created and received on the same machine still travels to the other PC.
      try {
        final columns = await db.rawQuery('PRAGMA table_info(purchase_orders)');
        final names = columns.map((col) => col['name'] as String).toSet();
        if (!names.contains('createdAt')) {
          await db.execute(
            'ALTER TABLE purchase_orders ADD COLUMN createdAt TEXT NOT NULL DEFAULT \'\'',
          );
          await db.execute(
            'UPDATE purchase_orders SET createdAt = orderDate WHERE createdAt = \'\'',
          );
        }
      } catch (e) {
        developer.log('Purchase order migration error: $e',
            name: 'DatabaseService');
      }
    }

    // Expenses Table (NEW)
    final expenseTableExists = await _tableExists(db, 'expenses');
    if (!expenseTableExists) {
      await db.execute('''
        CREATE TABLE expenses (
          id TEXT PRIMARY KEY,
          description TEXT NOT NULL,
          category TEXT NOT NULL,
          amount REAL NOT NULL,
          expenseDate TEXT NOT NULL,
          notes TEXT NOT NULL DEFAULT '',
          recordedBy TEXT NOT NULL DEFAULT '',
          paidTo TEXT NOT NULL DEFAULT '',
          createdAt TEXT NOT NULL DEFAULT ''
        )
      ''');
    }
    // Migration: expenses.createdAt is the record time (the user may back-date
    // expenseDate), used by the LAN mirror to ship the row reliably.
    try {
      final columns = await db.rawQuery('PRAGMA table_info(expenses)');
      final names = columns.map((col) => col['name'] as String).toSet();
      final hasCreatedAt = names.contains('createdAt');
      if (!hasCreatedAt) {
        await db.execute(
          "ALTER TABLE expenses ADD COLUMN createdAt TEXT NOT NULL DEFAULT ''",
        );
        await db.execute(
          "UPDATE expenses SET createdAt = expenseDate WHERE createdAt = ''",
        );
      }
      // Migration: 'paidTo' records whom the money was handed to (a supplier
      // collecting from the drawer, a worker, the landlord...), so the owner
      // can reconcile the cash drawer at the end of the day.
      if (!names.contains('paidTo')) {
        await db.execute(
          "ALTER TABLE expenses ADD COLUMN paidTo TEXT NOT NULL DEFAULT ''",
        );
      }
    } catch (e) {
      developer.log('Expense migration error: $e', name: 'DatabaseService');
    }

    // Wastage Table (NEW)
    final wastageTableExists = await _tableExists(db, 'wastages');
    if (!wastageTableExists) {
      await db.execute('''
        CREATE TABLE wastages (
          id TEXT PRIMARY KEY,
          productId TEXT NOT NULL,
          productName TEXT NOT NULL,
          quantity REAL NOT NULL,
          reason TEXT NOT NULL,
          lossValue REAL NOT NULL,
          batchId TEXT NOT NULL DEFAULT '',
          batchNumber TEXT NOT NULL DEFAULT '',
          notes TEXT NOT NULL DEFAULT '',
          recordedBy TEXT NOT NULL DEFAULT '',
          wastageDate TEXT NOT NULL,
          createdAt TEXT NOT NULL,
          updatedAt TEXT,
          FOREIGN KEY (productId) REFERENCES products(id)
        )
      ''');
    } else {
      // Migration: an in-place edit (quantity, reason, date) bumps this stamp
      // so the LAN mirror clock moves and the other PC sees the correction.
      try {
        final columns = await db.rawQuery('PRAGMA table_info(wastages)');
        final names = columns.map((col) => col['name'] as String).toSet();
        if (!names.contains('updatedAt')) {
          await db.execute('ALTER TABLE wastages ADD COLUMN updatedAt TEXT');
        }
      } catch (e) {
        developer.log('Wastage migration error: $e', name: 'DatabaseService');
      }
    }

    // Supplier payments (cash / cheque made TO suppliers for goods received)
    final supplierPaymentsTableExists =
        await _tableExists(db, 'supplier_payments');
    if (!supplierPaymentsTableExists) {
      await db.execute('''
        CREATE TABLE supplier_payments (
          id TEXT PRIMARY KEY,
          supplierId TEXT NOT NULL,
          supplierName TEXT NOT NULL DEFAULT '',
          amount REAL NOT NULL,
          method TEXT NOT NULL,
          chequeNumber TEXT NOT NULL DEFAULT '',
          bankName TEXT NOT NULL DEFAULT '',
          chequeDate TEXT,
          note TEXT NOT NULL DEFAULT '',
          paymentDate TEXT NOT NULL,
          createdAt TEXT NOT NULL,
          FOREIGN KEY (supplierId) REFERENCES suppliers(id)
        )
      ''');
    }

    // Supplier returns (goods sent BACK to a supplier; value is credited
    // against the outstanding balance and stock is taken out of the shelves).
    final supplierReturnsTableExists =
        await _tableExists(db, 'supplier_returns');
    if (!supplierReturnsTableExists) {
      await db.execute('''
        CREATE TABLE supplier_returns (
          id TEXT PRIMARY KEY,
          returnNumber TEXT NOT NULL DEFAULT '',
          supplierId TEXT NOT NULL,
          supplierName TEXT NOT NULL DEFAULT '',
          items TEXT NOT NULL DEFAULT '[]',
          total REAL NOT NULL DEFAULT 0,
          reason TEXT NOT NULL DEFAULT '',
          notes TEXT NOT NULL DEFAULT '',
          returnedBy TEXT NOT NULL DEFAULT '',
          returnDate TEXT NOT NULL,
          createdAt TEXT NOT NULL,
          replacement INTEGER NOT NULL DEFAULT 0,
          FOREIGN KEY (supplierId) REFERENCES suppliers(id)
        )
      ''');
    } else {
      try {
        // Marks a return the supplier settled in *goods* instead of money, so
        // the outstanding balance and the profit figure can leave it out (see
        // [SupplierReturn.replacement]).
        final cols = await db.rawQuery(
          'PRAGMA table_info(supplier_returns)',
        );
        if (!cols.any((col) => col['name'] == 'replacement')) {
          await db.execute(
            'ALTER TABLE supplier_returns '
            'ADD COLUMN replacement INTEGER NOT NULL DEFAULT 0',
          );
        }
      } catch (e) {
        developer.log('Supplier return migration error: $e',
            name: 'DatabaseService');
      }
    }

    // ============ SHOPPING BAGS (separate stock, own section) ============
    final shoppingBagsTable = await _tableExists(db, 'shopping_bags');
    if (!shoppingBagsTable) {
      await db.execute('''
        CREATE TABLE shopping_bags (
          id TEXT PRIMARY KEY,
          label TEXT NOT NULL,
          price REAL NOT NULL,
          buyingPrice REAL NOT NULL,
          quantity REAL NOT NULL DEFAULT 0,
          barcode TEXT NOT NULL DEFAULT '',
          createdAt TEXT NOT NULL,
          updatedAt TEXT NOT NULL
        )
      ''');
    } else {
      // A bundle can now carry a barcode typed in by hand (like a grocery
      // item), so the same bundle can be scanned at the POS counter. Existing
      // rows get an empty barcode — nothing else about them changes.
      try {
        final columns = await db.rawQuery('PRAGMA table_info(shopping_bags)');
        final names = columns.map((col) => col['name'] as String).toSet();
        if (!names.contains('barcode')) {
          await db.execute(
            "ALTER TABLE shopping_bags ADD COLUMN barcode TEXT NOT NULL DEFAULT ''",
          );
        }
      } catch (e) {
        developer.log('shopping_bags migration error: $e',
            name: 'DatabaseService');
      }
    }

    final shoppingBagUsageTable = await _tableExists(db, 'shopping_bag_usage');
    if (!shoppingBagUsageTable) {
      await db.execute('''
        CREATE TABLE shopping_bag_usage (
          id TEXT PRIMARY KEY,
          bagId TEXT NOT NULL,
          bagLabel TEXT NOT NULL DEFAULT '',
          bagPrice REAL NOT NULL DEFAULT 0,
          bagCost REAL NOT NULL DEFAULT 0,
          quantity REAL NOT NULL,
          value REAL NOT NULL DEFAULT 0,
          type TEXT NOT NULL,
          saleId TEXT NOT NULL DEFAULT '',
          createdAt TEXT NOT NULL
        )
      ''');
    } else {
      try {
        final columns =
            await db.rawQuery('PRAGMA table_info(shopping_bag_usage)');
        final names = columns.map((col) => col['name'] as String).toSet();
        if (!names.contains('value')) {
          await db.execute(
            'ALTER TABLE shopping_bag_usage ADD COLUMN value REAL NOT NULL DEFAULT 0',
          );
        }
      } catch (e) {
        developer.log('shopping_bag_usage migration error: $e',
            name: 'DatabaseService');
      }
    }

    // One-time cleanup: the first release auto-created four Rs 3 / 5 / 10 / 20
    // "bag tier" rows. Bags are now bought, used and sold as whole bulk
    // bundles, so drop those untouched seeded rows (never a row that has stock
    // or usage history) to leave the owner with a clean, empty bulk list.
    try {
      await db.rawDelete(
        "DELETE FROM shopping_bags WHERE quantity = 0 AND label IN "
        "('Rs 3 bag', 'Rs 5 bag', 'Rs 10 bag', 'Rs 20 bag') "
        "AND id NOT IN (SELECT DISTINCT bagId FROM shopping_bag_usage)",
      );
    } catch (e) {
      developer.log('legacy shopping-bag cleanup error: $e',
          name: 'DatabaseService');
    }

    // Shop Settings Table
    final settingsTableExists = await _tableExists(db, 'shop_settings');
    if (!settingsTableExists) {
      await db.execute('''
        CREATE TABLE shop_settings (
          shopName TEXT PRIMARY KEY,
          address TEXT NOT NULL,
          phone TEXT NOT NULL,
          email TEXT NOT NULL,
          currency TEXT NOT NULL,
          currencySymbol TEXT NOT NULL,
          printerName TEXT NOT NULL,
          enablePrinting INTEGER NOT NULL,
          paperWidth INTEGER NOT NULL,
          backupLocalPath TEXT NOT NULL DEFAULT '',
          enableGoogleDriveBackup INTEGER NOT NULL DEFAULT 0,
          googleDriveAccessToken TEXT NOT NULL DEFAULT '',
          googleDriveFolderId TEXT NOT NULL DEFAULT '',
          googleDriveAdminEmail TEXT NOT NULL DEFAULT '',
          isServerMode INTEGER NOT NULL DEFAULT 0,
          networkPort INTEGER NOT NULL DEFAULT 8180,
          serverIpFallback TEXT NOT NULL DEFAULT '',
          useAutoDiscovery INTEGER NOT NULL DEFAULT 1,
          cashDrawerEnabled INTEGER NOT NULL DEFAULT 1,
          cashDrawerPin INTEGER NOT NULL DEFAULT 2,
          cashDrawerPulseOnMs INTEGER NOT NULL DEFAULT 120,
          cashDrawerPulseOffMs INTEGER NOT NULL DEFAULT 240,
          cashDrawerPrinterName TEXT NOT NULL DEFAULT '',
          cashDrawerOpenOnCardOnly INTEGER NOT NULL DEFAULT 1,
          scaleBarcodeEnabled INTEGER NOT NULL DEFAULT 0,
          scaleBarcodePrefix TEXT NOT NULL DEFAULT '2',
          scaleBarcodeLength INTEGER NOT NULL DEFAULT 12,
          scaleBarcodeItemLength INTEGER NOT NULL DEFAULT 5,
          scaleBarcodePriceMode INTEGER NOT NULL DEFAULT 0,
          scaleBarcodeCheckDigit INTEGER NOT NULL DEFAULT 1,
          updatedAt TEXT NOT NULL
        )
      ''');

      // Insert default shop settings only on first creation
      try {
        await db.insert('shop_settings', ShopSettings().toMap());
      } catch (e) {
        // Already exists
      }
    } else {
      try {
        final columns = await db.rawQuery('PRAGMA table_info(shop_settings)');
        final names = columns.map((col) => col['name'] as String).toSet();

        if (!names.contains('backupLocalPath')) {
          await db.execute(
            "ALTER TABLE shop_settings ADD COLUMN backupLocalPath TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('enableGoogleDriveBackup')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN enableGoogleDriveBackup INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (!names.contains('googleDriveAccessToken')) {
          await db.execute(
            "ALTER TABLE shop_settings ADD COLUMN googleDriveAccessToken TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('googleDriveFolderId')) {
          await db.execute(
            "ALTER TABLE shop_settings ADD COLUMN googleDriveFolderId TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('googleDriveAdminEmail')) {
          await db.execute(
            "ALTER TABLE shop_settings ADD COLUMN googleDriveAdminEmail TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('isServerMode')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN isServerMode INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (!names.contains('networkPort')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN networkPort INTEGER NOT NULL DEFAULT 8180',
          );
        }
        if (!names.contains('serverIpFallback')) {
          await db.execute(
            "ALTER TABLE shop_settings ADD COLUMN serverIpFallback TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('useAutoDiscovery')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN useAutoDiscovery INTEGER NOT NULL DEFAULT 1',
          );
        }
        if (!names.contains('cashDrawerEnabled')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN cashDrawerEnabled INTEGER NOT NULL DEFAULT 1',
          );
        }
        if (!names.contains('cashDrawerPin')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN cashDrawerPin INTEGER NOT NULL DEFAULT 2',
          );
        }
        if (!names.contains('cashDrawerPulseOnMs')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN cashDrawerPulseOnMs INTEGER NOT NULL DEFAULT 120',
          );
        }
        if (!names.contains('cashDrawerPulseOffMs')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN cashDrawerPulseOffMs INTEGER NOT NULL DEFAULT 240',
          );
        }
        if (!names.contains('cashDrawerPrinterName')) {
          await db.execute(
            "ALTER TABLE shop_settings ADD COLUMN cashDrawerPrinterName TEXT NOT NULL DEFAULT ''",
          );
        }
        if (!names.contains('cashDrawerOpenOnCardOnly')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN cashDrawerOpenOnCardOnly INTEGER NOT NULL DEFAULT 1',
          );
        }
        if (!names.contains('scaleBarcodeEnabled')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN scaleBarcodeEnabled INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (!names.contains('scaleBarcodePrefix')) {
          await db.execute(
            "ALTER TABLE shop_settings ADD COLUMN scaleBarcodePrefix TEXT NOT NULL DEFAULT '2'",
          );
        }
        if (!names.contains('scaleBarcodeLength')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN scaleBarcodeLength INTEGER NOT NULL DEFAULT 12',
          );
        }
        if (!names.contains('scaleBarcodeItemLength')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN scaleBarcodeItemLength INTEGER NOT NULL DEFAULT 5',
          );
        }
        if (!names.contains('scaleBarcodePriceMode')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN scaleBarcodePriceMode INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (!names.contains('scaleBarcodeCheckDigit')) {
          await db.execute(
            'ALTER TABLE shop_settings ADD COLUMN scaleBarcodeCheckDigit INTEGER NOT NULL DEFAULT 1',
          );
        }
      } catch (e) {
        developer.log('Settings migration error: $e', name: 'DatabaseService');
      }
    }

    // ============== FEATURE TABLES ==============
    // Reload Cards (value ledger: each row is a Bought or Sold reload unit).
    final reloadTableExists = await _tableExists(db, 'reload_cards');
    if (!reloadTableExists) {
      await db.execute('''
        CREATE TABLE reload_cards (
          id TEXT PRIMARY KEY,
          cardNumber TEXT NOT NULL DEFAULT '',
          batchId TEXT NOT NULL DEFAULT '',
          supplier TEXT NOT NULL DEFAULT '',
          value REAL NOT NULL,
          cost REAL NOT NULL DEFAULT 0,
          status TEXT NOT NULL,
          customerPhone TEXT NOT NULL DEFAULT '',
          customerName TEXT NOT NULL DEFAULT '',
          createdAt TEXT NOT NULL,
          usedAt TEXT NOT NULL DEFAULT '',
          notes TEXT NOT NULL DEFAULT '',
          paidFrom TEXT NOT NULL DEFAULT '',
          updatedAt TEXT NOT NULL DEFAULT ''
        )
      ''');
    } else {
      try {
        final reloadCols = await db.rawQuery('PRAGMA table_info(reload_cards)');
        final hasBatchId = reloadCols.any((col) => col['name'] == 'batchId');
        if (!hasBatchId) {
          await db.execute(
            "ALTER TABLE reload_cards ADD COLUMN batchId TEXT NOT NULL DEFAULT ''",
          );
        }
        // The stamp an edit leaves behind. Without it the LAN mirror could not
        // tell an edited reload from the untouched row it started as, so a
        // corrected figure would never reach the other PC (see [updateReloadCard]
        // and the reload_cards entry in [_mirrorTables]).
        if (!reloadCols.any((col) => col['name'] == 'updatedAt')) {
          await db.execute(
            "ALTER TABLE reload_cards ADD COLUMN updatedAt TEXT NOT NULL DEFAULT ''",
          );
        }
        // Where the wholesale cost came from. A bank transfer never touches
        // the till, so only a cash buy may reduce the drawer; leaving legacy
        // rows empty keeps the change from inventing a payout for old data.
        if (!reloadCols.any((col) => col['name'] == 'paidFrom')) {
          await db.execute(
            "ALTER TABLE reload_cards ADD COLUMN paidFrom TEXT NOT NULL DEFAULT ''",
          );
        }
      } catch (e) {
        developer.log('Reload migration error: $e', name: 'DatabaseService');
      }
    }

    // Recipes (repack/packing recipes).
    final recipesTableExists = await _tableExists(db, 'recipes');
    if (!recipesTableExists) {
      await db.execute('''
        CREATE TABLE recipes (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          finishedProductId TEXT NOT NULL,
          finishedProductName TEXT NOT NULL,
          yieldQuantity REAL NOT NULL,
          notes TEXT NOT NULL DEFAULT '',
          createdAt TEXT NOT NULL,
          updatedAt TEXT NOT NULL
        )
      ''');
    }

    final recipeItemsTableExists = await _tableExists(db, 'recipe_items');
    if (!recipeItemsTableExists) {
      await db.execute('''
        CREATE TABLE recipe_items (
          id TEXT PRIMARY KEY,
          recipeId TEXT NOT NULL,
          componentProductId TEXT NOT NULL,
          componentName TEXT NOT NULL,
          quantityNeeded REAL NOT NULL,
          unit TEXT NOT NULL DEFAULT 'pcs'
        )
      ''');
    }

    // Productions (completed repack runs).
    final productionsTableExists = await _tableExists(db, 'productions');
    if (!productionsTableExists) {
      await db.execute('''
        CREATE TABLE productions (
          id TEXT PRIMARY KEY,
          recipeId TEXT NOT NULL,
          recipeName TEXT NOT NULL,
          finishedProductId TEXT NOT NULL,
          finishedProductName TEXT NOT NULL,
          quantityProduced REAL NOT NULL,
          totalComponentCost REAL NOT NULL,
          unitCost REAL NOT NULL,
          batchNumber TEXT NOT NULL DEFAULT '',
          notes TEXT NOT NULL DEFAULT '',
          producedAt TEXT NOT NULL,
          createdAt TEXT NOT NULL,
          producedBy TEXT NOT NULL DEFAULT ''
        )
      ''');
    }

    final productionComponentsTableExists =
        await _tableExists(db, 'production_components');
    if (!productionComponentsTableExists) {
      await db.execute('''
        CREATE TABLE production_components (
          id TEXT PRIMARY KEY,
          productionId TEXT NOT NULL,
          componentProductId TEXT NOT NULL,
          componentName TEXT NOT NULL,
          quantityUsed REAL NOT NULL,
          costPerUnit REAL NOT NULL,
          batchId TEXT NOT NULL DEFAULT '',
          batchNumber TEXT NOT NULL DEFAULT ''
        )
      ''');
    }

    // Cash drawer pulse events (exactly-once tracking per sale).
    final drawerTableExists = await _tableExists(db, 'drawer_events');
    if (!drawerTableExists) {
      await db.execute('''
        CREATE TABLE drawer_events (
          saleId TEXT PRIMARY KEY,
          invoiceNumber TEXT NOT NULL DEFAULT '',
          isCardOnly INTEGER NOT NULL DEFAULT 0,
          status TEXT NOT NULL,
          printerName TEXT NOT NULL DEFAULT '',
          errorMessage TEXT NOT NULL DEFAULT '',
          createdAt TEXT NOT NULL,
          updatedAt TEXT NOT NULL
        )
      ''');
    }

    await _createIndexes(db);
  }

  /// Creates the indexes that keep reports, history screens and the 2-PC mirror
  /// fast as the shop's tables grow month after month. Every report filters a
  /// large table by a date window; without an index each one is a full scan
  /// that gets slower all year. Foreign-key and status columns used by the
  /// detail screens and the mirror pull are covered too.
  ///
  /// Idempotent (`CREATE INDEX IF NOT EXISTS`), so it runs safely on every open
  /// and upgrades existing databases in place with no schema-version bump. A
  /// failure is logged, never fatal — a missing index only costs speed.
  Future<void> _createIndexes(Database db) async {
    const statements = [
      // Bills: date-window reports, history listing, refund lookups.
      'CREATE INDEX IF NOT EXISTS idx_sales_sale_date ON sales(saleDate)',
      'CREATE INDEX IF NOT EXISTS idx_sales_cashier ON sales(cashierId)',
      'CREATE INDEX IF NOT EXISTS idx_sales_customer_phone '
          'ON sales(customerPhone)',
      'CREATE INDEX IF NOT EXISTS idx_sales_invoice ON sales(invoiceNumber)',
      // Stock movement ledger (per product and by time).
      'CREATE INDEX IF NOT EXISTS idx_stock_history_product '
          'ON stock_history(productId)',
      'CREATE INDEX IF NOT EXISTS idx_stock_history_created '
          'ON stock_history(createdAt)',
      // Activity log: newest-first listing, filtered by category or person.
      'CREATE INDEX IF NOT EXISTS idx_activity_created '
          'ON activity_log(createdAt)',
      'CREATE INDEX IF NOT EXISTS idx_activity_category '
          'ON activity_log(category)',
      'CREATE INDEX IF NOT EXISTS idx_activity_user '
          'ON activity_log(userId)',
      // Catalog lookups.
      'CREATE INDEX IF NOT EXISTS idx_products_category ON products(categoryId)',
      'CREATE INDEX IF NOT EXISTS idx_products_name ON products(name)',
      'CREATE INDEX IF NOT EXISTS idx_customers_name ON customers(name)',
      'CREATE INDEX IF NOT EXISTS idx_customers_updated ON customers(updatedAt)',
      'CREATE INDEX IF NOT EXISTS idx_suppliers_updated ON suppliers(updatedAt)',
      // Batches: FIFO picks by product, the Expiry screen by date.
      'CREATE INDEX IF NOT EXISTS idx_batches_product '
          'ON product_batches(productId)',
      'CREATE INDEX IF NOT EXISTS idx_batches_expiry '
          'ON product_batches(expiryDate)',
      'CREATE INDEX IF NOT EXISTS idx_batches_received '
          'ON product_batches(receivedDate)',
      'CREATE INDEX IF NOT EXISTS idx_batches_updated '
          'ON product_batches(updatedAt)',
      // Goods received.
      'CREATE INDEX IF NOT EXISTS idx_grn_received '
          'ON goods_received_notes(receivedDate)',
      'CREATE INDEX IF NOT EXISTS idx_grn_created '
          'ON goods_received_notes(createdAt)',
      // Refunds: the queue filters by status; reports by date.
      'CREATE INDEX IF NOT EXISTS idx_refunds_status '
          'ON refund_returns(status)',
      'CREATE INDEX IF NOT EXISTS idx_refunds_created '
          'ON refund_returns(createdAt)',
      'CREATE INDEX IF NOT EXISTS idx_refunds_processed '
          'ON refund_returns(processedDate)',
      'CREATE INDEX IF NOT EXISTS idx_refunds_sale '
          'ON refund_returns(originalSaleId)',
      // Purchase orders.
      'CREATE INDEX IF NOT EXISTS idx_po_order_date '
          'ON purchase_orders(orderDate)',
      'CREATE INDEX IF NOT EXISTS idx_po_created '
          'ON purchase_orders(createdAt)',
      'CREATE INDEX IF NOT EXISTS idx_po_status ON purchase_orders(status)',
      // Expenses, wastage, supplier money.
      'CREATE INDEX IF NOT EXISTS idx_expenses_date ON expenses(expenseDate)',
      'CREATE INDEX IF NOT EXISTS idx_expenses_created ON expenses(createdAt)',
      'CREATE INDEX IF NOT EXISTS idx_wastages_date ON wastages(wastageDate)',
      'CREATE INDEX IF NOT EXISTS idx_wastages_created ON wastages(createdAt)',
      'CREATE INDEX IF NOT EXISTS idx_wastages_product ON wastages(productId)',
      'CREATE INDEX IF NOT EXISTS idx_supplier_payments_date '
          'ON supplier_payments(paymentDate)',
      'CREATE INDEX IF NOT EXISTS idx_supplier_payments_created '
          'ON supplier_payments(createdAt)',
      'CREATE INDEX IF NOT EXISTS idx_supplier_returns_date '
          'ON supplier_returns(returnDate)',
      'CREATE INDEX IF NOT EXISTS idx_supplier_returns_created '
          'ON supplier_returns(createdAt)',
      // Reload cards.
      'CREATE INDEX IF NOT EXISTS idx_reload_created ON reload_cards(createdAt)',
      'CREATE INDEX IF NOT EXISTS idx_reload_status ON reload_cards(status)',
      'CREATE INDEX IF NOT EXISTS idx_reload_used ON reload_cards(usedAt)',
      // Repack / production.
      'CREATE INDEX IF NOT EXISTS idx_productions_produced '
          'ON productions(producedAt)',
      'CREATE INDEX IF NOT EXISTS idx_production_components '
          'ON production_components(productionId)',
      'CREATE INDEX IF NOT EXISTS idx_recipe_items_recipe '
          'ON recipe_items(recipeId)',
      // Shopping bag usage log.
      'CREATE INDEX IF NOT EXISTS idx_bag_usage_bag '
          'ON shopping_bag_usage(bagId)',
      'CREATE INDEX IF NOT EXISTS idx_bag_usage_created '
          'ON shopping_bag_usage(createdAt)',
      'CREATE INDEX IF NOT EXISTS idx_bag_usage_sale '
          'ON shopping_bag_usage(saleId)',
    ];
    for (final sql in statements) {
      try {
        await db.execute(sql);
      } catch (e) {
        developer.log('Index error: $e', name: 'DatabaseService');
      }
    }
  }

  Future<bool> _tableExists(Database db, String tableName) async {
    final result = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
      [tableName],
    );
    return result.isNotEmpty;
  }

  // ============== CATEGORIES ==============
  Future<void> insertCategory(Category category) async {
    final db = await database;
    await db.insert(
      'categories',
      category.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('category');
  }

  Future<List<Category>> getAllCategories() async {
    final db = await database;
    final maps = await db.query('categories');
    return maps.map(Category.fromMap).toList();
  }

  Future<Category?> getCategoryById(String id) async {
    final db = await database;
    final maps = await db.query('categories', where: 'id = ?', whereArgs: [id]);
    if (maps.isNotEmpty) {
      return Category.fromMap(maps.first);
    }
    return null;
  }

  Future<Category?> getCategoryByName(String name) async {
    final db = await database;
    final maps =
        await db.query('categories', where: 'name = ?', whereArgs: [name]);
    if (maps.isNotEmpty) {
      return Category.fromMap(maps.first);
    }
    return null;
  }

  Future<void> updateCategory(Category category) async {
    final db = await database;
    await db.update(
      'categories',
      category.copyWith(updatedAt: DateTime.now()).toMap(),
      where: 'id = ?',
      whereArgs: [category.id],
    );
    BackupService.notifyTransaction('category');
  }

  Future<void> deleteCategory(String id) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('categories', where: 'id = ?', whereArgs: [id]);
      await _recordDeletion(txn, 'categories', id);
    });
    BackupService.notifyTransaction('category');
  }

  // ============== PRODUCTS ==============
  Future<void> insertProduct(Product product) async {
    try {
      final db = await database;

      // Check if product with same barcode already exists
      final existing = await db.query(
        'products',
        where: 'barcode = ?',
        whereArgs: [product.barcode],
      );

      if (existing.isNotEmpty) {
        throw Exception(
            'Product with barcode "${product.barcode}" already exists');
      }

      await db.insert(
        'products',
        product.toMap(),
        conflictAlgorithm: ConflictAlgorithm.fail,
      );
    } catch (e) {
      if (e.toString().contains('already exists')) {
        rethrow;
      }
      developer.log('Error inserting product: $e', name: 'DatabaseService');
      rethrow;
    }
    BackupService.notifyTransaction('product');
    await logActivity(
      category: 'Inventory',
      action: 'Added product',
      entityType: 'product',
      entityId: product.id,
      entityName: product.name,
      detail: 'New product "${product.name}" '
          '(barcode ${product.barcode.isEmpty ? '—' : product.barcode}) '
          'at stock ${product.quantity}',
      newValue: 'stock ${product.quantity}, '
          'sell ${product.sellingPrice}, buy ${product.buyingPrice}',
    );
  }

  Future<List<Product>> getAllProducts() async {
    final db = await database;
    final maps = await db.query('products');
    return maps.map(Product.fromMap).toList();
  }

  // ============== LAN SYNC (catalog pull from the server PC) ==============
  /// Upserts the catalog pushed by the admin PC (server) into this cashier's
  /// local database so the terminal keeps working even offline. Every row is
  /// overwritten by its server copy (admin owns the catalog).
  Future<void> upsertCatalog({
    required List<Map<String, dynamic>> products,
    List<Map<String, dynamic>> categories = const [],
    List<Map<String, dynamic>> customers = const [],
    List<Map<String, dynamic>> suppliers = const [],
  }) async {
    final db = await database;
    // An item edited here a moment ago must survive this pull: the host does
    // not have the change yet, so its copy is the *old* one, and writing it
    // over the local row would revert the edit on screen and then push that
    // reverted row back up — silently throwing the change away. The local copy
    // wins until the edit has actually been delivered (see
    // [queueProductEdit]).
    final pendingEdits = await pendingCatalogProductEdits();
    await db.transaction((txn) async {
      final now = DateTime.now().toIso8601String();
      for (final cat in categories) {
        final map = Map<String, dynamic>.from(cat);
        map['createdAt'] ??= now;
        map['updatedAt'] ??= now;
        try {
          await txn.insert(
            'categories',
            Category.fromMap(map).toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (_) {
          // Name or id conflict with a locally created category: keep local.
        }
      }

      for (final prod in products) {
        if (pendingEdits.contains(prod['id'] as String?)) continue;
        final map = Map<String, dynamic>.from(prod);
        map['createdAt'] ??= now;
        map['updatedAt'] ??= now;
        try {
          await txn.insert(
            'products',
            Product.fromMap(map).toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (_) {
          // Barcode or id conflict with a locally created product: keep local.
        }
      }

      for (final cust in customers) {
        final map = Map<String, dynamic>.from(cust);
        try {
          await txn.insert(
            'customers',
            Customer.fromMap(map).toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (_) {
          // Keep the local customer on any conflict.
        }
      }

      for (final sup in suppliers) {
        final map = Map<String, dynamic>.from(sup);
        try {
          await txn.insert(
            'suppliers',
            Supplier.fromMap(map).toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        } catch (_) {
          // Keep the local supplier on any conflict.
        }
      }
    });
    BackupService.notifyTransaction('catalog sync');
  }

  /// Applies the label-scale layout pushed by the admin PC in the catalog.
  /// Only the six scale fields are touched; every other local setting (printer,
  /// backup paths, network mode...) stays as this PC has it. Missing keys are
  /// ignored so an older server can never blank a locally set value.
  Future<void> applyScaleSettingsFromServer(Map<String, dynamic> scale) async {
    final current = await getShopSettings();
    final updated = current.copyWith(
      scaleBarcodeEnabled: scale['enabled'] as bool?,
      scaleBarcodePrefix: scale['prefix'] as String?,
      scaleBarcodeLength: (scale['length'] as num?)?.toInt(),
      scaleBarcodeItemLength: (scale['itemLength'] as num?)?.toInt(),
      scaleBarcodePriceMode: scale['priceMode'] as bool?,
      scaleBarcodeCheckDigit: scale['checkDigit'] as bool?,
    );
    await updateShopSettings(updated);
  }

  /// Cheap fingerprint of the catalog this PC owns.
  ///
  /// Client terminals save this value and only re-download the catalog when it
  /// changes, so a steady LAN link uses almost no WiFi data. Any rename, price
  /// change, stock move or new image on the server bumps the revision.
  Future<String> catalogRevision() async {
    final db = await database;
    Future<(int, String)> stamp(String table, String timeCol) async {
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c, MAX($timeCol) AS m FROM $table',
      );
      final row = rows.isEmpty ? const <String, Object?>{} : rows.first;
      return ((row['c'] as int? ?? 0), (row['m'] as String? ?? ''));
    }

    final p = await stamp('products', 'updatedAt');
    // …and fold in the catalogue stamp, because an edit arriving from a
    // terminal only guarantees that one (the row's `updatedAt` can already be
    // newer here, if that item has sold since). Without it the host would keep
    // the older fingerprint and never re-serve the new photo or name.
    String catalog = 'cat-';
    try {
      final rows = await db.rawQuery(
        'SELECT MAX(COALESCE(catalogUpdatedAt, \'\')) AS m FROM products',
      );
      if (rows.isNotEmpty) catalog = 'cat${rows.first['m'] ?? ''}';
    } catch (_) {
      // Column missing on an un-migrated DB: ignore, catalogue still syncs.
    }
    final c = await stamp('categories', 'updatedAt');
    final u = await stamp('customers', 'lastPurchaseDate');
    final s = await stamp('suppliers', 'updatedAt');
    // Fold in the label-scale layout so changing it on the admin PC bumps the
    // revision and every terminal re-pulls the catalog (and the new layout).
    String scale = 'sc-';
    try {
      final rows = await db.query(
        'shop_settings',
        columns: [
          'scaleBarcodeEnabled',
          'scaleBarcodePrefix',
          'scaleBarcodeLength',
          'scaleBarcodeItemLength',
          'scaleBarcodePriceMode',
          'scaleBarcodeCheckDigit',
        ],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final r = rows.first;
        scale = 'sc${r['scaleBarcodeEnabled']}|${r['scaleBarcodePrefix']}|'
            '${r['scaleBarcodeLength']}|${r['scaleBarcodeItemLength']}|'
            '${r['scaleBarcodePriceMode']}|${r['scaleBarcodeCheckDigit']}';
      }
    } catch (_) {
      // Column missing on an un-migrated DB: ignore, catalogue still syncs.
    }
    return 'p$p|$catalog|c$c|u$u|s$s|$scale';
  }

  /// Records a sale pushed to this PC by another terminal (the cashier).
  /// Assigns the *server's* invoice number so invoice sequences never collide
  /// across machines, deducts server-side stock FIFO, and is idempotent: a sale
  /// already received (same local sale id) is never stored twice.
  Future<Sale> recordRemoteSale(Sale incoming) async {
    final db = await database;
    // Idempotent: a sale already pushed with the same cashier-side id is a
    // retry, not a new sale.
    final existing = await db.query(
      'sales',
      where: 'id = ?',
      whereArgs: [incoming.id],
    );
    if (existing.isNotEmpty) {
      return incoming;
    }

    final cartItems = <CartItem>[];
    for (final item in incoming.items) {
      final product = await getProductById(item.productId);
      // An unknown product only means there is nothing to deduct — never a
      // reason to drop the sale. [completeSale] clamps stock at zero, and the
      // financial row is what the profit & loss report is built from, so
      // rejecting here would silently delete this shop's revenue.
      if (product == null) {
        continue;
      }
      cartItems.add(CartItem(
        id: item.loose ? '${product.id}#loose' : product.id,
        product: product,
        quantity: item.quantity,
        unitPrice: item.price,
        loose: item.loose,
        piecesPerBox: item.piecesPerBox,
      ));
    }

    final sequence = await getNextInvoiceSequence();
    final serverInvoice = formatInvoiceNumber(sequence);

    final sale = Sale(
      id: incoming.id,
      cashierId: incoming.cashierId,
      cashierName: incoming.cashierName,
      items: incoming.items,
      subtotal: incoming.subtotal,
      totalDiscount: incoming.totalDiscount,
      totalAmount: incoming.totalAmount,
      amountReceived: incoming.amountReceived,
      balance: incoming.balance,
      invoiceNumber: serverInvoice,
      paymentMethod: incoming.paymentMethod,
      saleDate: incoming.saleDate,
      notes: incoming.notes,
      // The cash/card split MUST survive the trip to this PC. Without it a
      // mirrored "Cash + Card" bill falls into the legacy payment-method branch
      // of [getCashDrawerSummary] and its whole total — card part included — is
      // counted as drawer cash, so the till is reported short by the card half
      // of every split bill.
      cashAmount: incoming.cashAmount,
      cardAmount: incoming.cardAmount,
    );
    await completeSale(sale, cartItems);
    BackupService.notifyTransaction('sale');
    return sale;
  }

  Future<Product?> getProductById(String id) async {
    final db = await database;
    final maps = await db.query('products', where: 'id = ?', whereArgs: [id]);
    if (maps.isNotEmpty) {
      return Product.fromMap(maps.first);
    }
    return null;
  }

  Future<Product?> getProductByBarcode(String barcode) async {
    final db = await database;
    final maps = await db.query(
      'products',
      where: 'barcode = ?',
      whereArgs: [barcode],
    );
    if (maps.isNotEmpty) {
      return Product.fromMap(maps.first);
    }
    return null;
  }

  /// Look up a product by barcode, tolerating leading zeros on either side.
  ///
  /// A label scale may zero-pad (or not) its item/PLU code, and the shopkeeper
  /// may type a different number of leading zeros into the product barcode, so
  /// a label item `00010` and a product barcode `0000010` are the same code for
  /// a scale scan. Exact match is always tried first, so normal EAN-13 barcodes
  /// (including ones that legitimately begin with `0`) are unaffected.
  Future<Product?> getProductByBarcodeLoose(String code) async {
    final trimmed = code.trim();
    if (trimmed.isEmpty) return null;
    final exact = await getProductByBarcode(trimmed);
    if (exact != null) return exact;
    final stripped = trimmed.replaceFirst(RegExp(r'^0+'), '');
    if (stripped.isEmpty) return null;
    final db = await database;
    final maps = await db.rawQuery(
      "SELECT * FROM products WHERE LTRIM(barcode, '0') = ? LIMIT 1",
      [stripped],
    );
    return maps.isNotEmpty ? Product.fromMap(maps.first) : null;
  }

  /// Saves a product. Set [catalogEdit] to false when the caller is only moving
  /// stock through this method (a refund paying out returned goods), so the
  /// host's catalogue revision does not churn and nothing has to be pushed.
  Future<void> updateProduct(Product product, {bool catalogEdit = true}) async {
    final db = await database;
    final now = DateTime.now();
    Product? before;
    try {
      final rows = await db.query('products',
          where: 'id = ?', whereArgs: [product.id], limit: 1);
      if (rows.isNotEmpty) before = Product.fromMap(rows.first);
    } catch (_) {
      // No prior row: treat as a plain write, still log the new values below.
    }
    await db.update(
      'products',
      product
          .copyWith(
            updatedAt: now,
            catalogUpdatedAt: catalogEdit ? now : null,
          )
          .toMap(),
      where: 'id = ?',
      whereArgs: [product.id],
    );
    if (catalogEdit) {
      // Remember it so the change reaches the host even though the mirror only
      // ever ships *new* product rows upwards (its clock is `createdAt`).
      await queueProductEdit(product.id);
    }
    BackupService.notifyTransaction('product');

    // Record only genuinely changed *details* — never a bare stock move, which
    // is already covered by stock history and would flood the log on every sale.
    if (before != null) {
      final changes = <String>[];
      final oldVals = <String>[];
      final newVals = <String>[];
      if (before.name != product.name) {
        changes.add('name');
        oldVals.add(before.name);
        newVals.add(product.name);
      }
      if ((before.sellingPrice - product.sellingPrice).abs() > 0.001) {
        changes.add('selling price');
        oldVals.add(before.sellingPrice.toStringAsFixed(2));
        newVals.add(product.sellingPrice.toStringAsFixed(2));
      }
      if ((before.buyingPrice - product.buyingPrice).abs() > 0.001) {
        changes.add('buying price');
        oldVals.add(before.buyingPrice.toStringAsFixed(2));
        newVals.add(product.buyingPrice.toStringAsFixed(2));
      }
      if (before.barcode != product.barcode) {
        changes.add('barcode');
        oldVals.add(before.barcode);
        newVals.add(product.barcode);
      }
      if (before.categoryId != product.categoryId) {
        changes.add('category');
        oldVals.add(before.categoryId);
        newVals.add(product.categoryId);
      }
      if (before.imagePath != product.imagePath) changes.add('image');
      if (changes.isNotEmpty) {
        await logActivity(
          category: 'Inventory',
          action: 'Updated product',
          entityType: 'product',
          entityId: product.id,
          entityName: product.name,
          detail: 'Changed ${changes.join(', ')} of "${product.name}"',
          oldValue: oldVals.join(', '),
          newValue: newVals.join(', '),
        );
      }
    }
  }

  /// Changes a product's on-hand quantity *correctly*: the difference is
  /// applied to the FIFO stock batches (reducing oldest-first, adding to the
  /// newest batch) and written to stock history, so the Batches and Expiry
  /// views can never drift away from the product total. Used by the Inventory
  /// edit form; refunds keep using [updateProduct] + [addBatchQuantity].
  Future<void> adjustProductStock({
    required String productId,
    required double newQuantity,
    String reason = 'Stock adjustment (Inventory edit)',
  }) async {
    final db = await database;
    double? oldQty;
    String productName = '';
    await db.transaction((txn) async {
      final maps =
          await txn.query('products', where: 'id = ?', whereArgs: [productId]);
      if (maps.isEmpty) return;
      final product = Product.fromMap(maps.first);
      final delta = newQuantity - product.quantity;
      if (delta.abs() < 0.0001) return;
      oldQty = product.quantity;
      productName = product.name;
      final now = DateTime.now().toIso8601String();

      if (delta < 0) {
        // Remove from the oldest batches first, exactly like a sale would.
        var remaining = -delta;
        final batchMaps = await txn.query(
          'product_batches',
          where: 'productId = ? AND quantity > 0',
          whereArgs: [productId],
        );
        final batches = batchMaps.map(ProductBatch.fromMap).toList()
          ..sort((a, b) {
            final byDate = a.receivedDate.compareTo(b.receivedDate);
            if (byDate != 0) return byDate;
            final expA = a.expiryDate;
            final expB = b.expiryDate;
            if (expA == null && expB == null) return 0;
            if (expA == null) return 1;
            if (expB == null) return -1;
            return expA.compareTo(expB);
          });
        for (final batch in batches) {
          if (remaining <= 0.0001) break;
          final take = batch.quantity < remaining ? batch.quantity : remaining;
          await txn.update(
            'product_batches',
            {'quantity': batch.quantity - take, 'updatedAt': now},
            where: 'id = ?',
            whereArgs: [batch.id],
          );
          remaining -= take;
        }
      } else {
        // Put the extra units into the newest batch, or open an adjustment
        // batch so the added stock is still traceable.
        final batchMaps = await txn.query(
          'product_batches',
          where: 'productId = ?',
          whereArgs: [productId],
          orderBy: 'receivedDate DESC',
          limit: 1,
        );
        if (batchMaps.isNotEmpty) {
          final batch = ProductBatch.fromMap(batchMaps.first);
          await txn.update(
            'product_batches',
            {
              'quantity': batch.quantity + delta,
              'initialQuantity': batch.initialQuantity + delta,
              'updatedAt': now,
            },
            where: 'id = ?',
            whereArgs: [batch.id],
          );
        } else {
          await txn.insert('product_batches', {
            'id': const Uuid().v4(),
            'productId': productId,
            'batchNumber': 'ADJ-${DateTime.now().millisecondsSinceEpoch}',
            'price': product.buyingPrice,
            'sellingPrice': product.sellingPrice,
            'quantity': delta,
            'initialQuantity': delta,
            'receivedDate': now,
            'supplierId': '',
            'notes': reason,
            'createdAt': now,
            'updatedAt': now,
          });
        }
      }

      await txn.update(
        'products',
        {'quantity': newQuantity, 'updatedAt': now},
        where: 'id = ?',
        whereArgs: [productId],
      );
      await txn.insert('stock_history', {
        'productId': productId,
        'productName': product.name,
        'quantityChanged': delta,
        'reason': reason,
        'createdAt': now,
      });
    });
    BackupService.notifyTransaction('product');
    if (oldQty != null) {
      await logActivity(
        category: 'Inventory',
        action: 'Adjusted stock',
        entityType: 'product',
        entityId: productId,
        entityName: productName,
        detail: 'Stock of "$productName" set to $newQuantity '
            '(${reason.isEmpty ? 'adjustment' : reason})',
        oldValue: oldQty!.toStringAsFixed(2),
        newValue: newQuantity.toStringAsFixed(2),
      );
    }
  }

  Future<void> deleteProduct(String id) async {
    final db = await database;
    String name = '';
    try {
      final rows = await db.query('products',
          where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isNotEmpty) name = rows.first['name'] as String? ?? '';
    } catch (_) {}
    await db.transaction((txn) async {
      await txn.delete('products', where: 'id = ?', whereArgs: [id]);
      await _recordDeletion(txn, 'products', id);
    });
    BackupService.notifyTransaction('product');
    await logActivity(
      category: 'Inventory',
      action: 'Deleted product',
      entityType: 'product',
      entityId: id,
      entityName: name,
      detail: 'Removed "${name.isEmpty ? id : name}" from the catalogue',
      oldValue: name,
    );
  }

  /// Records that [id] was removed from [table], in the same transaction as the
  /// delete itself.
  ///
  /// The mirror can only copy rows, so a plain DELETE silently leaves the item
  /// alive on the other PC. This one-line tombstone travels like any other row
  /// and [applyMirror] replays it there; writing it together with the delete
  /// means a crash mid-way can never lose the signal.
  Future<void> _recordDeletion(
    DatabaseExecutor txn,
    String table,
    String id,
  ) async {
    await txn.insert(
      'mirror_deletions',
      {
        'id': const Uuid().v4(),
        'tableName': table,
        'targetId': id,
        'deletedAt': DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<Product>> searchProducts(String query) async {
    final db = await database;
    final maps = await db.query(
      'products',
      where: 'name LIKE ? OR barcode LIKE ?',
      whereArgs: ['%$query%', '%$query%'],
    );
    return maps.map(Product.fromMap).toList();
  }

  Future<List<Product>> getProductsByCategory(String categoryId) async {
    final db = await database;
    final maps = await db.query(
      'products',
      where: 'categoryId = ?',
      whereArgs: [categoryId],
    );
    return maps.map(Product.fromMap).toList();
  }

  // ============== USERS ==============
  Future<void> insertUser(User user) async {
    final db = await database;
    await db.insert(
      'users',
      user.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('user');
  }

  Future<User?> getUserByUsername(String username) async {
    final db = await database;
    final maps = await db.query(
      'users',
      where: 'username = ?',
      whereArgs: [username],
    );
    if (maps.isNotEmpty) {
      return User.fromMap(maps.first);
    }
    return null;
  }

  Future<User?> getUserById(String id) async {
    final db = await database;
    final maps = await db.query('users', where: 'id = ?', whereArgs: [id]);
    if (maps.isNotEmpty) {
      return User.fromMap(maps.first);
    }
    return null;
  }

  Future<List<User>> getAllUsers() async {
    final db = await database;
    final maps = await db.query('users');
    return maps.map(User.fromMap).toList();
  }

  Future<void> updateUser(User user) async {
    final db = await database;
    await db.update(
      'users',
      user.toMap(),
      where: 'id = ?',
      whereArgs: [user.id],
    );
    BackupService.notifyTransaction('user');
  }

  Future<void> deleteUser(String id) async {
    final db = await database;
    await db.delete('users', where: 'id = ?', whereArgs: [id]);
    BackupService.notifyTransaction('user');
  }

  // ============== SALES ==============
  Future<void> insertSale(Sale sale) async {
    final db = await database;
    final saleData = sale.toMap();
    saleData['items'] = jsonEncode(sale.items.map((e) => e.toMap()).toList());
    await db.insert(
      'sales',
      saleData,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('sale');
  }

  Future<List<Sale>> getAllSales() async {
    final db = await database;
    final maps = await db.query('sales', orderBy: 'saleDate DESC');
    return maps.map((map) {
      final saleData = Map<String, dynamic>.from(map);
      saleData['items'] = jsonDecode(saleData['items'] as String);
      return Sale.fromMap(saleData);
    }).toList();
  }

  Future<Sale?> getSaleByInvoice(String invoice) async {
    if (invoice.trim().isEmpty) return null;
    final db = await database;
    final maps = await db.query(
      'sales',
      where: 'invoiceNumber = ?',
      whereArgs: [invoice.trim().toUpperCase()],
      limit: 1,
    );
    if (maps.isEmpty) {
      final maps2 = await db.query(
        'sales',
        where: 'invoiceNumber LIKE ?',
        whereArgs: ['%${invoice.trim()}%'],
        limit: 1,
      );
      if (maps2.isNotEmpty) {
        final saleData = Map<String, dynamic>.from(maps2.first);
        saleData['items'] = jsonDecode(saleData['items'] as String);
        return Sale.fromMap(saleData);
      }
      return null;
    }
    final saleData = Map<String, dynamic>.from(maps.first);
    saleData['items'] = jsonDecode(saleData['items'] as String);
    return Sale.fromMap(saleData);
  }

  Future<Sale?> getSaleById(String id) async {
    if (id.trim().isEmpty) return null;
    final db = await database;
    final maps =
        await db.query('sales', where: 'id = ?', whereArgs: [id.trim()]);
    if (maps.isNotEmpty) {
      final saleData = Map<String, dynamic>.from(maps.first);
      saleData['items'] = jsonDecode(saleData['items'] as String);
      return Sale.fromMap(saleData);
    }
    return null;
  }

  Future<List<Sale>> getSalesByDate(DateTime date) async {
    final db = await database;
    final startOfDay = DateTime(date.year, date.month, date.day);
    final endOfDay = startOfDay.add(const Duration(days: 1));

    final maps = await db.query(
      'sales',
      where: 'saleDate >= ? AND saleDate < ?',
      whereArgs: [startOfDay.toIso8601String(), endOfDay.toIso8601String()],
      orderBy: 'saleDate DESC',
    );

    return maps.map((map) {
      final saleData = Map<String, dynamic>.from(map);
      saleData['items'] = jsonDecode(saleData['items'] as String);
      return Sale.fromMap(saleData);
    }).toList();
  }

  /// Date columns are stored as ISO-8601 strings (`2026-10-20T11:49:13.500751`)
  /// and compared as **text**, so the two ends of a range have to be written
  /// the same way.
  ///
  /// This matters most for the exclusive end of a day. Passing the *literal*
  /// next-day midnight (`2026-10-21T00:00:00.000`) silently drops every sale
  /// from `23:59:59.001` onwards, because `...T23:59:59.6` sorts **after**
  /// `...T00:00:00.000`. It also risks double-counting a sale that lands exactly
  /// on midnight. Writing the end as `23:59:59.999` keeps whole days whole.
  static DateTime startOfDay(DateTime d) => DateTime(d.year, d.month, d.day);

  /// Last representable instant of [d]'s day, as stored by the app.
  static DateTime endOfDay(DateTime d) =>
      DateTime(d.year, d.month, d.day, 23, 59, 59, 999);

  /// The day [d] falls in, start and inclusive end — the range to use for
  /// "show me this one day's business".
  static (DateTime, DateTime) dayRange(DateTime d) =>
      (startOfDay(d), endOfDay(d));

  /// Inclusive ISO bounds for a query over `[start]..[end]`.
  ///
  /// Callers may pass either a whole day (`23:59:59`) or a bare next-midnight
  /// exclusive end; both are normalised so no sale at the tail of the day is
  /// lost. A mid-day custom range is trimmed to its final millisecond rather
  /// than being widened.
  static (String, String) isoBounds(DateTime start, DateTime end) {
    var lo = start;
    var hi = end;
    // A bare midnight end means "the day before it, in full".
    if (hi.hour == 0 &&
        hi.minute == 0 &&
        hi.second == 0 &&
        hi.millisecond == 0 &&
        hi.microsecond == 0 &&
        hi.isAfter(lo)) {
      hi = endOfDay(hi.subtract(const Duration(days: 1)));
    }
    if (hi.hour == 23 &&
        hi.minute == 59 &&
        hi.second == 59 &&
        hi.millisecond == 0) {
      hi = DateTime(hi.year, hi.month, hi.day, 23, 59, 59, 999);
    }
    return (lo.toIso8601String(), hi.toIso8601String());
  }

  Future<List<Sale>> getSalesByDateRange(DateTime start, DateTime end) async {
    final db = await database;
    final (fromIso, toIso) = isoBounds(start, end);
    final maps = await db.query(
      'sales',
      where: 'saleDate >= ? AND saleDate <= ?',
      whereArgs: [fromIso, toIso],
      orderBy: 'saleDate DESC',
    );

    return maps.map((map) {
      final saleData = Map<String, dynamic>.from(map);
      saleData['items'] = jsonDecode(saleData['items'] as String);
      return Sale.fromMap(saleData);
    }).toList();
  }

  /// What the cash drawer should hold for [start]..[end]: the cash handed in
  /// over the counter, less the cash paid back out again.
  ///
  /// This is the same rule the printed **Cashier Balance** report uses, so the
  /// figure on the dashboard and the figure on the sheet can never disagree.
  /// Card takings are reported separately because they never sit in the drawer.
  Future<
      ({
        double cashSales,
        double cardSales,
        double cashRefunds,
        double expenses,
        double supplierPayments,
        double reloadPurchases,
      })> getCashDrawerSummary(DateTime start, DateTime end) async {
    final db = await database;
    final sales = await getSalesByDateRange(start, end);
    final expenses = await getExpensesByDateRange(start, end);
    final refunds = await getRefundsByDateRange(start, end);

    var cashSales = 0.0;
    var cardSales = 0.0;
    for (final sale in sales) {
      if (sale.cashAmount > 0 || sale.cardAmount > 0) {
        // `cashAmount` is what the customer handed over, and the change goes
        // straight back out of the same notes. The drawer only keeps the bill
        // total minus the card part — a Rs 2,000 note on a Rs 1,500 bill must
        // record Rs 1,500 here, or the cashier counts the till short by every
        // rupee of change given.
        final kept = sale.totalAmount - sale.cardAmount;
        cashSales += kept > 0 ? kept : 0;
        cardSales += sale.cardAmount;
        continue;
      }
      // Older bills stored only a payment method: a cash bill's whole total
      // went into the drawer, a card bill's did not.
      final method = sale.paymentMethod.toLowerCase();
      if (method.contains('cash')) {
        cashSales += sale.totalAmount;
      } else if (method.contains('card')) {
        cardSales += sale.totalAmount;
      }
    }

    // Only a refund that was actually processed has handed cash back out of
    // the drawer; one still pending/approved has not moved money yet. The
    // date-range query returns both, so the status check belongs here — without
    // it the dashboard understated the till by every request not yet paid.
    var cashRefunds = 0.0;
    for (final refund in refunds) {
      final processed = refund.status.toLowerCase() == 'processed';
      final isCash = refund.refundMethod.toLowerCase() == 'cash';
      if (processed && isCash) {
        cashRefunds += refund.totalRefundAmount;
      }
    }

    var totalExpenses = 0.0;
    for (final expense in expenses) {
      totalExpenses += expense.amount;
    }

    final fromIso = isoBounds(start, end).$1;
    final toIso = isoBounds(start, end).$2;

    // Cash paid TO suppliers. A cheque is drawn on the bank, so it never leaves
    // the till; every other supplier payment settles in cash at the counter.
    var supplierPayments = 0.0;
    final paymentRows = await db.query(
      'supplier_payments',
      where: 'paymentDate >= ? AND paymentDate <= ?',
      whereArgs: [fromIso, toIso],
    );
    for (final row in paymentRows) {
      final method = (row['method'] as String? ?? '').toLowerCase();
      if (!method.contains('cheq')) {
        supplierPayments += (row['amount'] as num?)?.toDouble() ?? 0;
      }
    }

    // Cash paid to the ISP for reload value. It leaves the drawer the moment
    // the batch is bought, long before any of it is sold, so it belongs here.
    // Only buys marked as paid from the drawer count — a bank transfer must
    // never reduce the till, and legacy rows with no source stay out.
    var reloadPurchases = 0.0;
    final reloadRows = await db.query(
      'reload_cards',
      where: "status = 'bought' AND paidFrom = 'cash' "
          'AND createdAt >= ? AND createdAt <= ?',
      whereArgs: [fromIso, toIso],
    );
    for (final row in reloadRows) {
      reloadPurchases += (row['cost'] as num?)?.toDouble() ?? 0;
    }

    return (
      cashSales: cashSales,
      cardSales: cardSales,
      cashRefunds: cashRefunds,
      expenses: totalExpenses,
      supplierPayments: supplierPayments,
      reloadPurchases: reloadPurchases,
    );
  }

  // ============== RELOAD CARDS (VALUE LEDGER) ==============
  /// All reload records, newest first. Each row is one Bought or Sold reload
  /// unit; sold rows carry a [ReloadCard.batchId] back to the bought batch.
  Future<List<ReloadCard>> getAllReloadCards() async {
    final db = await database;
    final maps = await db.query('reload_cards', orderBy: 'createdAt DESC');
    return maps.map(ReloadCard.fromMap).toList();
  }

  /// Folds older, manually-typed supplier names onto the three real networks.
  ///
  /// Before the ISP list existed the supplier was free text, so the same
  /// network ended up split over several spellings ("Airtel" and "airtel",
  /// "Dialog" and "dialog"). Each spelling became its own bought batch, so a
  /// network's quota looked halved and "ran out" while another spelling of the
  /// same network still held value.
  ///
  /// For each network in [isps] this:
  ///  * leaves a single bought row as the surviving quota, choosing the one
  ///    that still has value left, or else the newest;
  ///  * sums every other bought row of that network into it (value and cost),
  ///    so the total is unchanged — only the grouping moves;
  ///  * re-points every sale of those batches at the survivor, so no sale is
  ///    left referencing a row that is gone;
  ///  * renames the survivor to the canonical spelling.
  ///
  /// **Nothing is deleted.** The absorbed bought rows are kept with value and
  /// cost set to 0 and a note recording the merge, so the purchase history and
  /// its invoice numbers can still be read.
  ///
  /// This is a **one-time repair**, guarded by a marker in `sync_meta`: once it
  /// has run on a machine it never runs again, on every later launch. Returns
  /// the number of batches that were absorbed (0 when it was skipped).
  Future<int> mergeReloadSuppliers(List<String> isps) async {
    final db = await database;
    const marker = 'reload_supplier_merge_v1';
    if (await getSyncMeta(marker) != null) return 0;

    final rows = await db.query('reload_cards');
    final cards = rows.map(ReloadCard.fromMap).toList();

    String canonicalOf(String supplier) {
      final s = supplier.trim().toLowerCase();
      for (final isp in isps) {
        if (isp.toLowerCase() == s) return isp;
      }
      return '';
    }

    var absorbed = 0;
    for (final isp in isps) {
      final bought = cards
          .where((c) => c.status == 'bought' && canonicalOf(c.supplier) == isp)
          .toList();
      if (bought.length < 2) {
        // Still fix the spelling when there is only one row, so the quota
        // matches the list exactly and merges on the next buy.
        if (bought.length == 1 && bought.single.supplier != isp) {
          await db.update(
            'reload_cards',
            {'supplier': isp},
            where: 'id = ?',
            whereArgs: [bought.single.id],
          );
        }
        continue;
      }

      // Survive on the batch that still has value, else the newest one — that
      // is the one the cashier has been selling from.
      double remainingOf(ReloadCard b) {
        final sold = cards
            .where((c) => c.status == 'sold' && c.batchId == b.id)
            .fold<double>(0, (s, c) => s + c.value);
        return b.value - sold;
      }

      bought.sort((a, b) {
        final ra = remainingOf(a) > 0.005 ? 1 : 0;
        final rb = remainingOf(b) > 0.005 ? 1 : 0;
        if (ra != rb) return rb - ra;
        return b.createdAt.compareTo(a.createdAt);
      });
      final survivor = bought.first;
      final others = bought.skip(1).toList();

      var value = survivor.value;
      var cost = survivor.cost;
      final mergedFrom = <String>[];

      for (final other in others) {
        value += other.value;
        cost += other.cost;
        absorbed++;
        mergedFrom.add(other.cardNumber.isEmpty ? other.id : other.cardNumber);

        // Move every sale of the absorbed batch onto the survivor, so no sale
        // points at a batch that is about to become empty.
        await db.update(
          'reload_cards',
          {'batchId': survivor.id},
          where: 'batchId = ?',
          whereArgs: [other.id],
        );

        // Keep the row (nothing is deleted) but empty it and mark why.
        await db.update(
          'reload_cards',
          {
            'value': 0,
            'cost': 0,
            'supplier': isp,
            'notes': [
              if ((other.notes ?? '').trim().isNotEmpty) other.notes!.trim(),
              'Merged into $isp quota'
                  '${other.cardNumber.isEmpty ? '' : ' (was ${other.cardNumber})'}',
            ].join(' · '),
            'updatedAt': DateTime.now().toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [other.id],
        );
      }

      final stamp = DateTime.now().toIso8601String();
      await db.update(
        'reload_cards',
        {
          'supplier': isp,
          'value': _round2(value),
          'cost': _round2(cost),
          'updatedAt': stamp,
        },
        where: 'id = ?',
        whereArgs: [survivor.id],
      );

      if (mergedFrom.isNotEmpty) {
        await logActivity(
          category: 'Reload',
          action: 'Reload batches merged',
          entityType: 'reload',
          entityId: survivor.id,
          entityName: survivor.cardNumber,
          detail: 'Merged ${mergedFrom.join(', ')} into the $isp quota',
          newValue: 'value ${_round2(value).toStringAsFixed(2)}, '
              'cost ${_round2(cost).toStringAsFixed(2)}',
        );
      }
    }

    // Record that the repair has run, so it never runs again on this machine.
    await setSyncMeta(marker, DateTime.now().toIso8601String());
    if (absorbed > 0) {
      BackupService.notifyTransaction('reload merge');
    }
    return absorbed;
  }

  static double _round2(double v) => (v * 100).roundToDouble() / 100.0;

  /// Reload (top-up) performance for a date range: the value sold to customers,
  /// the margin the shop earned on it and how many reload sales there were.
  ///
  /// Only the **margin** counts towards profit — the wholesale cost of the card
  /// is paid to the ISP and is already netted out here, so it is never also
  /// counted as an expense. Sold rows are dated by `usedAt`, falling back to
  /// `createdAt` for any legacy row that has no timestamp.
  Future<Map<String, dynamic>> getReloadSummary(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    const stamp =
        "CASE WHEN usedAt IS NULL OR usedAt = '' THEN createdAt ELSE usedAt END";
    final rows = await db.query(
      'reload_cards',
      where: "status = 'sold' AND $stamp >= ? AND $stamp <= ?",
      whereArgs: [start.toIso8601String(), end.toIso8601String()],
    );
    var soldValue = 0.0;
    var profit = 0.0;
    for (final row in rows) {
      final value = (row['value'] as num?)?.toDouble() ?? 0;
      final cost = (row['cost'] as num?)?.toDouble() ?? 0;
      soldValue += value;
      profit += value - cost;
    }
    return {
      'soldValue': soldValue,
      'profit': profit,
      'count': rows.length,
    };
  }

  /// Money paid out on processed refunds and money still owed on pending or
  /// approved refunds within a window, plus their counts.
  ///
  /// A processed refund is dated by when it was paid out (`processedDate`,
  /// falling back to `createdAt` for legacy rows); a pending/approved one is
  /// dated by when it was raised.
  ///
  /// `loss` is the full cash handed back. `restockValue` is the cost value of
  /// the goods that came back onto the shelf at the exact price the shop paid
  /// for them (the original sale line's recorded FIFO cost), so the P&L can
  /// credit that COGS back instead of charging the refund twice.
  Future<Map<String, dynamic>> _refundSummary(
    String fromIso,
    String toIso,
  ) async {
    final db = await database;
    final rows = await db.query('refund_returns');
    var loss = 0.0;
    var restockValue = 0.0;
    var pending = 0.0;
    var processed = 0;
    var pendingCount = 0;
    bool inRange(String? stamp) =>
        stamp != null &&
        stamp.isNotEmpty &&
        stamp.compareTo(fromIso) >= 0 &&
        stamp.compareTo(toIso) <= 0;
    for (final row in rows) {
      final amount = (row['totalRefundAmount'] as num?)?.toDouble() ?? 0;
      final status = (row['status'] as String? ?? '').toLowerCase();
      if (status == 'processed') {
        final processedOn =
            (row['processedDate'] as String?)?.isNotEmpty == true
                ? row['processedDate'] as String?
                : row['createdAt'] as String?;
        if (inRange(processedOn)) {
          loss += amount;
          processed++;
          restockValue += await _refundRestockValue(row);
        }
      } else if (status == 'pending' || status == 'approved') {
        if (inRange(row['createdAt'] as String?)) {
          pending += amount;
          pendingCount++;
        }
      }
    }
    return {
      'loss': loss,
      'restockValue': restockValue,
      'pending': pending,
      'count': processed,
      'pendingCount': pendingCount,
    };
  }

  /// The refunds that were PROCESSED inside the window — the money that actually
  /// left the till — with the day it left and the amount that left.
  ///
  /// A processed refund is dated by `processedDate`, never by when it was
  /// raised: a return raised on Monday and paid out on Tuesday must come off
  /// **Tuesday's** takings, because Tuesday is the day the till actually
  /// changed. This is what makes a day's sale come **down** when an item is
  /// returned — the bill keeps its original total, and the money handed back
  /// is taken off the day it was handed back.
  ///
  /// Pending and approved refunds are deliberately left out: no money has left
  /// the till yet, so nothing has come off the day's sale yet either.
  Future<List<({DateTime day, double amount})>> getProcessedRefundsByDay(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final (fromIso, toIso) = isoBounds(start, end);
    final rows = await db.query('refund_returns');
    final out = <({DateTime day, double amount})>[];
    for (final row in rows) {
      final status = (row['status'] as String? ?? '').toLowerCase();
      if (status != 'processed') continue;
      final stamp = (row['processedDate'] as String?)?.isNotEmpty == true
          ? row['processedDate'] as String?
          : row['createdAt'] as String?;
      if (stamp == null || stamp.isEmpty) continue;
      if (stamp.compareTo(fromIso) < 0 || stamp.compareTo(toIso) > 0) continue;
      final when = DateTime.parse(stamp);
      out.add((
        day: DateTime(when.year, when.month, when.day),
        amount: (row['totalRefundAmount'] as num?)?.toDouble() ?? 0,
      ));
    }
    return out;
  }

  /// The cost value of the goods one processed refund put back on the shelf.
  ///
  /// Each returned line is valued at what the shop actually paid when it was
  /// sold (the original bill line's recorded FIFO cost price). When the
  /// originating bill cannot be found the product's buying price is used
  /// instead, divided by the box size for break-bulk so a loose line is not
  /// inflated by the whole box.
  ///
  /// A **reload** line is skipped: a top-up is not stock, so its cost was
  /// never booked as cost of goods sold in the first place. Crediting it back
  /// here would take money off the cost line for goods that were never in it,
  /// and the top-up's margin is booked in the reload ledger instead.
  Future<double> _refundRestockValue(Map<String, dynamic> row) async {
    final rawItems = row['items'];
    if (rawItems is! String || rawItems.isEmpty) return 0;
    final List<dynamic> decoded;
    try {
      decoded = jsonDecode(rawItems) as List;
    } catch (_) {
      return 0;
    }
    Sale? sale = await getSaleByInvoice(row['originalSaleId'] as String? ?? '');
    sale ??= await getSaleById(row['originalSaleId'] as String? ?? '');

    var total = 0.0;
    for (final raw in decoded) {
      final item =
          (raw as Map).map((key, value) => MapEntry(key.toString(), value));
      final productId = item['productId'] as String? ?? '';
      final quantity = (item['quantity'] as num?)?.toDouble() ?? 0;
      final saleItemId = item['saleItemId'] as String? ?? '';
      if (quantity <= 0 || productId.isEmpty) continue;
      // A reload top-up is not stock: it was never booked as cost of goods
      // sold, so there is no cost to credit back. Its margin is booked in the
      // reload ledger, and returning it un-sells that ledger row instead.
      if (productId.startsWith('reload:')) continue;

      SaleItem? line;
      if (sale != null) {
        for (final l in sale.items) {
          if (l.id == saleItemId || l.productId == productId) {
            line = l;
            break;
          }
        }
      }

      double restockValue = 0;
      if (line != null && line.costPrice > 0 && line.quantity > 0.000001) {
        // The original bill knows whether the line sold whole boxes or loose
        // pieces, so its own stock fraction gives the true cost of the goods
        // coming back: a loose line costs `costPrice / piecesPerBox` per piece
        // (its `stockQuantity / quantity`), and only the returned share of the
        // line comes back, so scale by `quantity / line.quantity`.
        final returnedFraction = quantity / line.quantity;
        restockValue = line.costPrice * line.stockQuantity * returnedFraction;
      } else {
        final product = await getProductById(productId);
        if (product != null) {
          final unitCost = (product.isBreakBulk && product.piecesPerBox > 1)
              ? product.buyingPrice / product.piecesPerBox
              : product.buyingPrice;
          restockValue = unitCost * quantity;
        }
      }
      total += restockValue;
    }
    return total;
  }

  Future<void> insertReloadCard(ReloadCard card) async {
    final db = await database;
    await db.insert(
      'reload_cards',
      card.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('reload card');
    final sold = card.status == 'sold';
    await logActivity(
      category: 'Reload',
      action: sold ? 'Reload sold' : 'Reload bought',
      entityType: 'reload',
      entityId: card.id,
      entityName: card.cardNumber,
      detail: sold
          ? 'Sold ${card.value.toStringAsFixed(2)} reload'
              '${card.customerName == null || card.customerName!.isEmpty ? '' : ' to ${card.customerName}'}'
          : 'Bought ${card.value.toStringAsFixed(2)} reload from '
              '${card.supplier.isEmpty ? '—' : card.supplier}'
              '${card.paidFrom.isEmpty ? '' : ' (paid ${card.paidFrom})'}',
      newValue: 'value ${card.value.toStringAsFixed(2)}, '
          'cost ${card.cost.toStringAsFixed(2)}',
    );
  }

  Future<void> updateReloadCard(ReloadCard card) async {
    final db = await database;
    // Leaving an edit stamp behind is what makes it travel. The mirror's clock
    // for this table is MAX(createdAt, usedAt, updatedAt), so without a fresh
    // stamp an edited reload would look identical to the row it was a second
    // ago: the revision check would keep pulling (its `value` sum had changed)
    // while the row itself never qualified for the incremental pull — so the
    // other PC kept showing the old figure for ever, on every heartbeat.
    await db.update(
      'reload_cards',
      {
        ...card.toMap(),
        'updatedAt': DateTime.now().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [card.id],
    );
    BackupService.notifyTransaction('reload card');
    await logActivity(
      category: 'Reload',
      action: 'Reload edited',
      entityType: 'reload',
      entityId: card.id,
      entityName: card.cardNumber,
      detail: 'Edited ${card.status} reload '
          '${card.cardNumber.isEmpty ? card.id : card.cardNumber}',
      newValue: 'value ${card.value.toStringAsFixed(2)}, '
          'cost ${card.cost.toStringAsFixed(2)}, status ${card.status}',
    );
  }

  Future<void> deleteReloadCard(String id) async {
    final db = await database;
    String label = id;
    try {
      final rows = await db.query('reload_cards',
          where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isNotEmpty) {
        final c = ReloadCard.fromMap(rows.first);
        label = c.cardNumber.isEmpty ? id : c.cardNumber;
      }
    } catch (_) {}
    // Record the tombstone in the same transaction as the delete, so a reload
    // record the admin removes on one PC is removed on the other too (the
    // mirror can only copy rows — a plain DELETE would leave it alive there).
    await db.transaction((txn) async {
      await txn.delete('reload_cards', where: 'id = ?', whereArgs: [id]);
      await _recordDeletion(txn, 'reload_cards', id);
    });
    BackupService.notifyTransaction('reload card');
    await logActivity(
      category: 'Reload',
      action: 'Reload deleted',
      entityType: 'reload',
      entityId: id,
      entityName: label,
      detail: 'Removed reload $label',
      oldValue: label,
    );
  }

  // ============== CASH DRAWER EVENTS ==============
  /// True when a drawer pulse has already been successfully sent for a sale,
  /// so a double tap / app restart can never pop the drawer twice.
  Future<bool> wasDrawerCommandSent(String saleId) async {
    final db = await database;
    final maps = await db.query(
      'drawer_events',
      columns: ['status'],
      where: 'saleId = ? AND status = ?',
      whereArgs: [saleId, 'sent'],
      limit: 1,
    );
    return maps.isNotEmpty;
  }

  /// Records the outcome of a drawer pulse attempt (exactly one row per sale).
  Future<void> upsertDrawerEvent({
    required String saleId,
    required String invoiceNumber,
    required bool isCardOnly,
    required String status,
    required String printerName,
    required String errorMessage,
  }) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    final existing = await db.query(
      'drawer_events',
      columns: ['saleId'],
      where: 'saleId = ?',
      whereArgs: [saleId],
      limit: 1,
    );
    if (existing.isEmpty) {
      await db.insert('drawer_events', {
        'saleId': saleId,
        'invoiceNumber': invoiceNumber,
        'isCardOnly': isCardOnly ? 1 : 0,
        'status': status,
        'printerName': printerName,
        'errorMessage': errorMessage,
        'createdAt': now,
        'updatedAt': now,
      });
    } else {
      await db.update(
        'drawer_events',
        {
          'invoiceNumber': invoiceNumber,
          'isCardOnly': isCardOnly ? 1 : 0,
          'status': status,
          'printerName': printerName,
          'errorMessage': errorMessage,
          'updatedAt': now,
        },
        where: 'saleId = ?',
        whereArgs: [saleId],
      );
    }
  }

  // ============== INVOICE NUMBERING ==============
  /// Atomically increments and returns the next sale invoice sequence.
  Future<int> getNextInvoiceSequence() async {
    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'counters',
        where: 'name = ?',
        whereArgs: ['sale_invoice'],
      );
      var current = rows.isNotEmpty ? (rows.first['value'] as int) : 0;
      current += 1;
      if (rows.isEmpty) {
        await txn
            .insert('counters', {'name': 'sale_invoice', 'value': current});
      } else {
        await txn.update(
          'counters',
          {'value': current},
          where: 'name = ?',
          whereArgs: ['sale_invoice'],
        );
      }
      return current;
    });
  }

  // ============== FIFO / BATCH PRICING ==============
  /// Batches for a product that still have stock, oldest received first.
  ///
  /// Expired batches are excluded (a batch whose expiry has passed must never
  /// be sold), so FIFO picking, the effective price and [completeSale] all
  /// only ever touch sellable stock. Batches without an expiry date remain
  /// sellable — not everything carries one.
  Future<List<ProductBatch>> _fifoBatches(
    DatabaseExecutor db,
    String productId,
  ) async {
    final maps = await db.query(
      'product_batches',
      where:
          'productId = ? AND quantity > 0 AND (expiryDate IS NULL OR expiryDate > ?)',
      whereArgs: [productId, DateTime.now().toIso8601String()],
    );
    final batches = maps.map(ProductBatch.fromMap).toList();
    batches.sort((a, b) {
      final byDate = a.receivedDate.compareTo(b.receivedDate);
      if (byDate != 0) return byDate;
      final expA = a.expiryDate;
      final expB = b.expiryDate;
      if (expA != null && expB != null) return expA.compareTo(expB);
      if (expA != null) return -1;
      if (expB != null) return 1;
      return 0;
    });
    return batches;
  }

  /// The price to charge for the next unit of [product], taken from the oldest
  /// batch that has a batch-specific selling price. Falls back to the
  /// product's current selling price when no priced batch is available.
  Future<double> getEffectiveSellingPrice(Product product) async {
    final db = await database;
    final batches = await _fifoBatches(db, product.id);
    for (final batch in batches) {
      if (batch.sellingPrice > 0) return batch.sellingPrice;
    }
    return product.sellingPrice;
  }

  /// Works out which batches (oldest first) would fulfil [quantity] of
  /// [product], the effective sale price and the weighted cost. Read-only;
  /// the actual deduction happens in [completeSale].
  Future<FifoPlan> getFifoPlan(Product product, double quantity) async {
    final db = await database;
    final batches = await _fifoBatches(db, product.id);

    final allocations = <BatchAllocation>[];
    var remaining = quantity;
    double costSum = 0;
    double priceSum = 0;
    var qtySum = 0.0;

    for (final batch in batches) {
      if (remaining <= 0) break;
      final take = batch.quantity < remaining ? batch.quantity : remaining;
      final price =
          batch.sellingPrice > 0 ? batch.sellingPrice : product.sellingPrice;
      allocations.add(BatchAllocation(
        batchId: batch.id,
        batchNumber: batch.batchNumber,
        quantity: take,
        unitPrice: price,
        costPrice: batch.price,
      ));
      costSum += batch.price * take;
      priceSum += price * take;
      qtySum += take;
      remaining -= take;
    }

    if (remaining > 0) {
      allocations.add(BatchAllocation(
        batchId: '',
        batchNumber: 'No batch',
        quantity: remaining,
        unitPrice: product.sellingPrice,
        costPrice: product.buyingPrice,
      ));
      costSum += product.buyingPrice * remaining;
      priceSum += product.sellingPrice * remaining;
      qtySum += remaining;
    }

    return FifoPlan(
      allocations: allocations,
      effectivePrice: qtySum > 0 ? priceSum / qtySum : product.sellingPrice,
      weightedCost: qtySum > 0 ? costSum / qtySum : product.buyingPrice,
    );
  }

  /// Persists a completed sale and deducts stock from product batches (FIFO)
  /// and the product total in a single transaction. This keeps batch prices
  /// accurate: stock bought at the old price is sold first at the old price.
  Future<void> completeSale(Sale sale, List<CartItem> items) async {
    final db = await database;
    await db.transaction((txn) async {
      final saleData = sale.toMap();
      saleData['items'] = jsonEncode(sale.items.map((e) => e.toMap()).toList());
      await txn.insert(
        'sales',
        saleData,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      final nowDate = DateTime.now();
      final now = nowDate.toIso8601String();
      for (final item in items) {
        if (item.isReload) {
          // Reload (top-up) sold on a bill. The money is already on the bill as
          // a normal line; the only thing left to move is the VALUE, which we
          // take out of the batch it was sold from by writing the same `sold`
          // row the admin's "Sell Reload" action records. Remaining value and
          // profit are derived from these rows, so the reload ledger — and the
          // LAN mirror that carries it — stays exact.
          //
          // No product or bag stock moves here.
          final sold = ReloadCard(
            id: const Uuid().v4(),
            cardNumber: item.reloadCardNumber,
            batchId: item.reloadBatchId,
            supplier: item.reloadSupplier,
            value: (item.unitPrice * item.quantity * 100).roundToDouble() / 100,
            cost: (item.reloadCost * item.quantity * 100).roundToDouble() / 100,
            status: 'sold',
            // The reload sheet's own customer wins over the bill's: a top-up is
            // for one phone even when the bill is otherwise anonymous.
            customerName: item.reloadCustomerName.trim().isNotEmpty
                ? item.reloadCustomerName.trim()
                : (sale.customerName.trim().isEmpty ? null : sale.customerName),
            customerPhone: item.reloadCustomerPhone.trim().isNotEmpty
                ? item.reloadCustomerPhone.trim()
                : (sale.customerPhone.trim().isEmpty
                    ? null
                    : sale.customerPhone),
            createdAt: nowDate,
            usedAt: nowDate,
            notes: (item.reloadNote ?? '').trim().isEmpty
                ? 'Bill ${sale.invoiceNumber}'
                : '${item.reloadNote} · Bill ${sale.invoiceNumber}',
          );
          await txn.insert(
            'reload_cards',
            sold.toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          continue;
        }
        if (item.isBag) {
          // Bag line on the bill. Two very different cases:
          //
          // 1. The line carries a real `shopping_bags` row id — a bag the shop
          //    defined in the Shopping Bags section, sold as whole bundles from
          //    the POS bag picker or from that screen itself. The bundle stock
          //    moves HERE, in the same transaction as the bill, and the move is
          //    logged as a `customer_sell` row, so bundles sold, their value and
          //    their profit are always counted without anyone typing anything
          //    in by hand.
          // 2. The line is a plain price charge (Rs 3 / 5 / 10 …) with no row
          //    behind it — the little bags a customer pays for at the counter.
          //    Only the money stays on the bill; no stock anywhere moves.
          //
          // Either way product stock is never touched.
          final bagRows = await txn.query(
            'shopping_bags',
            where: 'id = ?',
            whereArgs: [item.bagId],
          );
          if (bagRows.isNotEmpty) {
            final bag = ShoppingBag.fromMap(bagRows.first);
            // Never below zero: if the till and this row raced, take what is
            // really on the shelf and let the bill through. A cashier must
            // never be blocked at the counter by a stock row.
            final wanted = item.quantity;
            final taken = bag.quantity <= 0
                ? 0.0
                : (bag.quantity < wanted ? bag.quantity : wanted);
            if (taken > 0) {
              await txn.update(
                'shopping_bags',
                {'quantity': bag.quantity - taken, 'updatedAt': now},
                where: 'id = ?',
                whereArgs: [bag.id],
              );
              await txn.insert(
                'shopping_bag_usage',
                ShoppingBagUsage(
                  bagId: bag.id,
                  bagLabel: bag.label,
                  bagPrice: bag.price,
                  bagCost: bag.buyingPrice,
                  quantity: taken,
                  type: 'customer_sell',
                  saleId: sale.id,
                  createdAt: nowDate,
                ).toMap(),
              );
            }
          }
          continue;
        }
        // Stock is tracked in the product's own unit (boxes). A loose line
        // takes only a fraction of a box, so deduct its stock quantity rather
        // than its piece count.
        final stockTake = item.stockQuantity;
        var remaining = stockTake;
        final batches = await _fifoBatches(txn, item.product.id);
        for (final batch in batches) {
          if (remaining <= 0) break;
          final take = batch.quantity < remaining ? batch.quantity : remaining;
          await txn.update(
            'product_batches',
            {'quantity': batch.quantity - take},
            where: 'id = ?',
            whereArgs: [batch.id],
          );
          remaining -= take;
        }

        final productMaps = await txn.query(
          'products',
          where: 'id = ?',
          whereArgs: [item.product.id],
        );
        if (productMaps.isNotEmpty) {
          final product = Product.fromMap(productMaps.first);
          var newQty =
              (product.quantity - stockTake).clamp(0.0, double.infinity);
          // Snap break-bulk stock back onto an exact piece boundary so selling
          // one stick at a time can never accumulate floating-point drift.
          if (product.isBreakBulk) {
            newQty =
                (newQty * product.piecesPerBox).round() / product.piecesPerBox;
          }
          await txn.update(
            'products',
            {'quantity': newQty, 'updatedAt': now},
            where: 'id = ?',
            whereArgs: [product.id],
          );
        }

        await txn.insert('stock_history', {
          'productId': item.product.id,
          'productName': item.product.name,
          'quantityChanged': -stockTake,
          'reason': 'Sale ${sale.invoiceLabel}',
          'createdAt': now,
        });
      }
    });
    BackupService.notifyTransaction('bill');
  }

  // ============== SHOPPING BAGS (bulk bundles, separate stock & usage) ======

  Future<List<ShoppingBag>> getShoppingBags() async {
    final db = await database;
    final maps = await db.query('shopping_bags', orderBy: 'price ASC');
    return maps.map(ShoppingBag.fromMap).toList();
  }

  Future<ShoppingBag?> getShoppingBagById(String id) async {
    final db = await database;
    final maps = await db.query(
      'shopping_bags',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (maps.isEmpty) return null;
    return ShoppingBag.fromMap(maps.first);
  }

  /// Looks up a bulk bag by the barcode the owner typed on the bundle, so the
  /// POS can put a bundle on a bill by scanning it exactly like a grocery item.
  /// Blank codes never match (an un-barcoded bag must not swallow every empty
  /// scan), and when two bags share a code the cheapest is returned.
  Future<ShoppingBag?> getShoppingBagByBarcode(String barcode) async {
    final code = barcode.trim();
    if (code.isEmpty) return null;
    final db = await database;
    final maps = await db.query(
      'shopping_bags',
      where: 'barcode = ?',
      whereArgs: [code],
      orderBy: 'price ASC',
      limit: 1,
    );
    if (maps.isEmpty) return null;
    return ShoppingBag.fromMap(maps.first);
  }

  /// True when another bulk bag already uses [barcode]. Used by the add/edit
  /// form to stop two bundles sharing one code (which would make a scan
  /// ambiguous). [excludeId] lets a bag keep its own barcode while editing.
  Future<bool> shoppingBagBarcodeTaken(String barcode,
      {String? excludeId}) async {
    final code = barcode.trim();
    if (code.isEmpty) return false;
    final db = await database;
    final maps = await db.query(
      'shopping_bags',
      where: excludeId == null ? 'barcode = ?' : 'barcode = ? AND id != ?',
      whereArgs: excludeId == null ? [code] : [code, excludeId],
      limit: 1,
    );
    return maps.isNotEmpty;
  }

  /// Adds a bulk bag or saves an edit (name, bundle buying/selling price).
  /// Quantity is not changed here — use [recordShoppingBagMovement] so every
  /// stock change is logged for the daily sold / shop-use report.
  Future<void> upsertShoppingBag(ShoppingBag bag) async {
    final db = await database;
    bag.updatedAt = DateTime.now();
    await db.insert(
      'shopping_bags',
      bag.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('shopping-bag');
  }

  Future<void> deleteShoppingBag(String id) async {
    final db = await database;
    await db.delete('shopping_bags', where: 'id = ?', whereArgs: [id]);
    BackupService.notifyTransaction('shopping-bag');
  }

  /// Moves bag stock and logs the movement.
  ///
  /// * `quantity > 0` → stock in (`type == 'restock'`)
  /// * `quantity < 0` → stock out (`type == 'shop_use'`, valued at cost for
  ///   profit & loss). Customer sells are handled atomically inside
  ///   [completeSale] with the sale.
  ///
  /// Returns false when the bag is missing or the movement would take the
  /// stock below zero.
  Future<bool> recordShoppingBagMovement({
    required String bagId,
    required double quantity,
    required String type,
    String saleId = '',
  }) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    var ok = false;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'shopping_bags',
        where: 'id = ?',
        whereArgs: [bagId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final bag = ShoppingBag.fromMap(rows.first);
      var next = bag.quantity + quantity;
      if (next < 0) return;
      next = next.clamp(0.0, double.infinity);
      await txn.update(
        'shopping_bags',
        {'quantity': next, 'updatedAt': now},
        where: 'id = ?',
        whereArgs: [bagId],
      );
      await txn.insert(
        'shopping_bag_usage',
        ShoppingBagUsage(
          bagId: bag.id,
          bagLabel: bag.label,
          bagPrice: bag.price,
          bagCost: bag.buyingPrice,
          quantity: quantity.abs(),
          type: type,
          saleId: saleId,
        ).toMap(),
      );
      ok = true;
    });
    if (ok) BackupService.notifyTransaction('shopping-bag');
    return ok;
  }

  /// How bags were used between two dates: sold to customers and used by the
  /// shop itself — counts, money (value) and cost — plus restocks.
  Future<Map<String, dynamic>> getShoppingBagSummary(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final maps = await db.query(
      'shopping_bag_usage',
      where: 'createdAt >= ? AND createdAt <= ?',
      whereArgs: [start.toIso8601String(), end.toIso8601String()],
    );

    var soldQty = 0.0, soldValue = 0.0, soldCost = 0.0;
    var usedQty = 0.0, usedValue = 0.0, usedCost = 0.0;
    var restockQty = 0.0;
    for (final m in maps) {
      final u = ShoppingBagUsage.fromMap(m);
      switch (u.type) {
        case 'customer_sell':
          soldQty += u.quantity;
          soldValue += u.value;
          soldCost += u.cost;
        case 'shop_use':
          usedQty += u.quantity;
          usedValue += u.value;
          usedCost += u.cost;
        case 'restock':
          restockQty += u.quantity;
      }
    }

    return {
      'soldQty': soldQty,
      'soldValue': soldValue,
      'soldCost': soldCost,
      'soldProfit': soldValue - soldCost,
      'usedQty': usedQty,
      'usedValue': usedValue,
      'usedCost': usedCost,
      'restockQty': restockQty,
      'sales': maps.length,
    };
  }

  /// Recent bag movements (newest first) for the history list.
  Future<List<ShoppingBagUsage>> getShoppingBagUsageHistory(
      {int limit = 50}) async {
    final db = await database;
    final maps = await db.query(
      'shopping_bag_usage',
      orderBy: 'createdAt DESC',
      limit: limit,
    );
    return maps.map(ShoppingBagUsage.fromMap).toList();
  }

  /// Every bag movement between two dates (newest first). Used by the Shopping
  /// Bags screen to show, **per bag type**, how many bundles were sold to
  /// customers, used in the shop and restocked in the selected period — the
  /// detailed breakdown the owner asked for without opening each bag.
  Future<List<ShoppingBagUsage>> getShoppingBagUsageBetween(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final maps = await db.query(
      'shopping_bag_usage',
      where: 'createdAt >= ? AND createdAt <= ?',
      whereArgs: [start.toIso8601String(), end.toIso8601String()],
      orderBy: 'createdAt DESC',
    );
    return maps.map(ShoppingBagUsage.fromMap).toList();
  }

  /// Shop-use counted **per bag type** between two dates.
  ///
  /// This is the figure the client was actually after: the shop takes bundles
  /// for its own use through the day (a `shop_use` movement) and needs to see,
  /// without opening each bag, how many bundles of each type went to the shop
  /// and what that cost. Results keep the bag order they came in (newest-bag
  /// usage first) and carry the bundle count, the notional value and the cost.
  Future<List<ShoppingBagUsage>> getShoppingBagShopUseDetail(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final maps = await db.query(
      'shopping_bag_usage',
      where: "type = 'shop_use' AND createdAt >= ? AND createdAt <= ?",
      whereArgs: [start.toIso8601String(), end.toIso8601String()],
      orderBy: 'createdAt DESC',
    );
    return maps.map(ShoppingBagUsage.fromMap).toList();
  }

  /// Look up a product by barcode (exact) or, failing that, by exact name.
  /// This lets a scanner configured to send the item code work even when the
  /// code differs from the barcode.
  Future<Product?> getProductByCode(String code) async {
    final trimmed = code.trim();
    if (trimmed.isEmpty) return null;
    final byBarcode = await getProductByBarcode(trimmed);
    if (byBarcode != null) return byBarcode;
    final db = await database;
    final maps = await db.query(
      'products',
      where: 'LOWER(name) = ?',
      whereArgs: [trimmed.toLowerCase()],
    );
    if (maps.isNotEmpty) return Product.fromMap(maps.first);
    return null;
  }

  // ============== GOODS RECEIVED NOTES ==============
  /// Returns the next daily GRN number, e.g. GRN-20260919-0003.
  Future<String> getNextGrnNumber() async {
    final db = await database;
    final now = DateTime.now();
    final startOfDay = DateTime(now.year, now.month, now.day).toIso8601String();
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM goods_received_notes WHERE receivedDate >= ?',
      [startOfDay],
    );
    final count = rows.isNotEmpty ? (rows.first['c'] as int) : 0;
    String two(int n) => n.toString().padLeft(2, '0');
    final seq = (count + 1).toString().padLeft(4, '0');
    return 'GRN-${now.year}${two(now.month)}${two(now.day)}-$seq';
  }

  /// Records received goods: increases stock, creates/merges a batch with its
  /// own cost and selling price, updates the product prices to the latest and
  /// writes stock history — all atomically.
  Future<void> receiveGoodsNote(GoodsReceivedNote grn) async {
    final db = await database;
    await db.transaction((txn) async {
      final now = DateTime.now().toIso8601String();
      for (final item in grn.items) {
        final productMaps = await txn.query(
          'products',
          where: 'id = ?',
          whereArgs: [item.productId],
        );
        if (productMaps.isEmpty) continue;
        final product = Product.fromMap(productMaps.first);

        await txn.update(
          'products',
          {
            'quantity': product.quantity + item.quantity,
            'buyingPrice': item.costPrice,
            'sellingPrice': item.sellingPrice > 0
                ? item.sellingPrice
                : product.sellingPrice,
            'updatedAt': now,
          },
          where: 'id = ?',
          whereArgs: [item.productId],
        );

        final batchNumber =
            item.batchNumber.isNotEmpty ? item.batchNumber : grn.grnNumber;
        final existing = await txn.query(
          'product_batches',
          where: 'productId = ? AND batchNumber = ?',
          whereArgs: [item.productId, batchNumber],
        );
        if (existing.isNotEmpty) {
          final batch = ProductBatch.fromMap(existing.first);
          final updateData = <String, dynamic>{
            'quantity': batch.quantity + item.quantity,
            'initialQuantity': batch.initialQuantity + item.quantity,
            'price': item.costPrice,
            'sellingPrice':
                item.sellingPrice > 0 ? item.sellingPrice : batch.sellingPrice,
            'updatedAt': now,
          };
          // A re-delivery under the same batch number may carry a new (or its
          // first) expiry date — never silently drop it.
          if (item.expiryDate != null) {
            updateData['expiryDate'] = item.expiryDate!.toIso8601String();
          }
          await txn.update(
            'product_batches',
            updateData,
            where: 'id = ?',
            whereArgs: [batch.id],
          );
        } else {
          await txn.insert('product_batches', {
            'id': const Uuid().v4(),
            'productId': item.productId,
            'batchNumber': batchNumber,
            'price': item.costPrice,
            'sellingPrice': item.sellingPrice,
            'expiryDate': item.expiryDate?.toIso8601String(),
            'quantity': item.quantity,
            'initialQuantity': item.quantity,
            'receivedDate': grn.receivedDate.toIso8601String(),
            'supplierId': grn.supplierId,
            'notes': 'GRN ${grn.grnNumber}',
            'createdAt': now,
            'updatedAt': now,
          });
        }

        await txn.insert('stock_history', {
          'productId': item.productId,
          'productName': item.productName,
          'quantityChanged': item.quantity,
          'reason': 'GRN ${grn.grnNumber} received',
          'createdAt': now,
        });
      }

      final data = grn.toMap();
      data['items'] = jsonEncode(grn.items.map((e) => e.toMap()).toList());
      await txn.insert(
        'goods_received_notes',
        data,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
    BackupService.notifyTransaction('goods received');
    final itemCount = grn.items.length;
    final totalQty = grn.items.fold<double>(0, (sum, i) => sum + i.quantity);
    await logActivity(
      category: 'GRN',
      action: 'Goods received',
      entityType: 'grn',
      entityId: grn.id,
      entityName: grn.grnNumber,
      detail: 'Received $itemCount line(s), $totalQty unit(s) on '
          '${grn.grnNumber}'
          '${grn.supplierName.isEmpty ? '' : ' from ${grn.supplierName}'}',
      newValue: 'total ${grn.total.toStringAsFixed(2)}',
    );
  }

  Future<List<GoodsReceivedNote>> getAllGoodsReceivedNotes() async {
    final db = await database;
    final maps =
        await db.query('goods_received_notes', orderBy: 'receivedDate DESC');
    return maps.map(GoodsReceivedNote.fromMap).toList();
  }

  // ============== STOCK HISTORY ==============
  Future<void> addStockHistory(
    String productId,
    String productName,
    double quantityChanged,
    String reason,
  ) async {
    final db = await database;
    await db.insert('stock_history', {
      'productId': productId,
      'productName': productName,
      'quantityChanged': quantityChanged,
      'reason': reason,
      'createdAt': DateTime.now().toIso8601String(),
    });
  }

  Future<List<Map<String, dynamic>>> getStockHistory(String productId) async {
    final db = await database;
    return db.query(
      'stock_history',
      where: 'productId = ?',
      whereArgs: [productId],
      orderBy: 'createdAt DESC',
    );
  }

  // ============== SHOP SETTINGS ==============
  Future<ShopSettings> getShopSettings() async {
    final db = await database;
    final maps = await db.query('shop_settings');
    if (maps.isNotEmpty) {
      return ShopSettings.fromMap(maps.first);
    }
    return ShopSettings();
  }

  Future<void> updateShopSettings(ShopSettings settings) async {
    final db = await database;
    final updated = await db.update(
      'shop_settings',
      settings.toMap(),
      where: '1 = 1',
    );

    if (updated == 0) {
      await db.insert('shop_settings', settings.toMap());
    }
    BackupService.notifyTransaction('shop settings');
  }

  // ============== REPORTS ==============
  Future<Map<String, dynamic>> getDailySalesReport(DateTime date) async {
    final sales = await getSalesByDate(date);

    double totalRevenue = 0;
    var totalTransactions = 0;
    var totalItemsSold = 0.0;
    final itemsBreakdown = <String, double>{};

    for (final sale in sales) {
      totalRevenue += sale.totalAmount;
      totalTransactions++;
      for (final item in sale.items) {
        totalItemsSold += item.quantity;
        itemsBreakdown[item.productName] =
            (itemsBreakdown[item.productName] ?? 0) + item.quantity;
      }
    }

    return {
      'date': date,
      'totalRevenue': totalRevenue,
      'totalTransactions': totalTransactions,
      'totalItemsSold': totalItemsSold,
      'itemsBreakdown': itemsBreakdown,
      'sales': sales,
    };
  }

  Future<Map<String, dynamic>> getMonthlySalesReport(
    int year,
    int month,
  ) async {
    final startDate = DateTime(year, month, 1);
    final endDate =
        month == 12 ? DateTime(year + 1, 1, 1) : DateTime(year, month + 1, 1);

    final sales = await getSalesByDateRange(
      startDate,
      endDate.subtract(const Duration(seconds: 1)),
    );

    double totalRevenue = 0;
    var totalTransactions = 0;
    final itemsBreakdown = <String, double>{};
    final dailyRevenue = <int, double>{};

    for (final sale in sales) {
      totalRevenue += sale.totalAmount;
      totalTransactions++;

      final day = sale.saleDate.day;
      dailyRevenue[day] = (dailyRevenue[day] ?? 0) + sale.totalAmount;

      for (final item in sale.items) {
        itemsBreakdown[item.productName] =
            (itemsBreakdown[item.productName] ?? 0) + item.quantity;
      }
    }

    // Sort items by quantity (best sellers first)
    final sortedItems = itemsBreakdown.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    return {
      'year': year,
      'month': month,
      'totalRevenue': totalRevenue,
      'totalTransactions': totalTransactions,
      'dailyRevenue': dailyRevenue,
      'bestSellingItems': sortedItems.take(10).toList(),
      'sales': sales,
    };
  }

  // ============== CUSTOMERS ==============
  Future<void> insertCustomer(Customer customer) async {
    final db = await database;
    final map = customer.toMap();
    // Always stamp the mirror clock so the other PC picks the row up even when
    // the caller built the object from an older copy.
    map['updatedAt'] = DateTime.now().toIso8601String();
    await db.insert(
      'customers',
      map,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('customer');
  }

  Future<List<Customer>> getAllCustomers() async {
    final db = await database;
    final maps = await db.query('customers', orderBy: 'createdAt DESC');
    return maps.map(Customer.fromMap).toList();
  }

  Future<Customer?> getCustomerById(String id) async {
    final db = await database;
    final maps = await db.query('customers', where: 'id = ?', whereArgs: [id]);
    if (maps.isNotEmpty) {
      return Customer.fromMap(maps.first);
    }
    return null;
  }

  Future<Customer?> getCustomerByPhone(String phone) async {
    final db = await database;
    final maps =
        await db.query('customers', where: 'phone = ?', whereArgs: [phone]);
    if (maps.isNotEmpty) {
      return Customer.fromMap(maps.first);
    }
    return null;
  }

  Future<void> updateCustomer(Customer customer) async {
    final db = await database;
    final map = customer.toMap();
    map['updatedAt'] = DateTime.now().toIso8601String();
    await db.update(
      'customers',
      map,
      where: 'id = ?',
      whereArgs: [customer.id],
    );
    BackupService.notifyTransaction('customer');
  }

  Future<void> deleteCustomer(String id) async {
    final db = await database;
    await db.delete('customers', where: 'id = ?', whereArgs: [id]);
    BackupService.notifyTransaction('customer');
  }

  Future<List<Customer>> searchCustomers(String query) async {
    final db = await database;
    final maps = await db.query(
      'customers',
      where: 'name LIKE ? OR phone LIKE ? OR email LIKE ?',
      whereArgs: ['%$query%', '%$query%', '%$query%'],
    );
    return maps.map(Customer.fromMap).toList();
  }

  Future<void> updateCustomerAfterSale(String customerId, double amount) async {
    final customer = await getCustomerById(customerId);
    if (customer != null) {
      final updatedCustomer = customer.copyWith(
        totalSpent: customer.totalSpent + amount,
        totalTransactions: customer.totalTransactions + 1,
        lastPurchaseDate: DateTime.now(),
      );
      await updateCustomer(updatedCustomer);
    }
  }

  /// Bumps the customer's spend totals after a completed sale.
  /// The POS is cash-and-carry only (no customer credit or loyalty).
  Future<void> updateCustomerPurchaseStats({
    required String customerId,
    required double amountSpent,
  }) async {
    final customer = await getCustomerById(customerId);
    if (customer == null) return;
    final updatedCustomer = customer.copyWith(
      totalSpent: customer.totalSpent + amountSpent,
      totalTransactions: customer.totalTransactions + 1,
      lastPurchaseDate: DateTime.now(),
    );
    await updateCustomer(updatedCustomer);
  }

  // ============== EXPENSES ==============
  Future<void> insertExpense(Expense expense) async {
    final db = await database;
    final map = expense.toMap();
    if ((map['createdAt'] as String?)?.isEmpty ?? true) {
      map['createdAt'] = DateTime.now().toIso8601String();
    }
    await db.insert(
      'expenses',
      map,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('expense');
    await logActivity(
      category: 'Expenses',
      action: 'Expense recorded',
      entityType: 'expense',
      entityId: expense.id,
      entityName: expense.description,
      detail: 'Recorded ${expense.category} expense '
          '${expense.amount.toStringAsFixed(2)}'
          '${expense.paidTo.isEmpty ? '' : ' paid to ${expense.paidTo}'}'
          '${expense.description.isEmpty ? '' : ' — ${expense.description}'}',
      newValue: expense.amount.toStringAsFixed(2),
    );
  }

  Future<List<Expense>> getAllExpenses() async {
    final db = await database;
    final maps = await db.query('expenses', orderBy: 'expenseDate DESC');
    return maps.map(Expense.fromMap).toList();
  }

  Future<List<Expense>> getExpensesByDateRange(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final (fromIso, toIso) = isoBounds(start, end);
    final maps = await db.query(
      'expenses',
      where: 'expenseDate >= ? AND expenseDate <= ?',
      whereArgs: [fromIso, toIso],
      orderBy: 'expenseDate DESC',
    );
    return maps.map(Expense.fromMap).toList();
  }

  Future<List<ActivityLogEntry>> getActivityLog({
    int limit = 1000,
    DateTime? from,
    DateTime? to,
    String? category,
    String? userId,
  }) async {
    final db = await database;
    final where = <String>[];
    final args = <String>[];
    if (from != null) {
      where.add('createdAt >= ?');
      args.add(from.toIso8601String());
    }
    if (to != null) {
      where.add('createdAt <= ?');
      args.add(to.toIso8601String());
    }
    if (category != null && category.trim().isNotEmpty) {
      where.add('category = ?');
      args.add(category.trim());
    }
    if (userId != null && userId.trim().isNotEmpty) {
      where.add('userId = ?');
      args.add(userId.trim());
    }
    final maps = await db.query(
      'activity_log',
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'createdAt DESC',
      limit: limit,
    );
    return maps.map((m) => ActivityLogEntry.fromMap(m)).toList();
  }

  Future<void> logActivity({
    required String category,
    required String action,
    required String entityType,
    required String entityId,
    required String entityName,
    required String detail,
    String oldValue = '',
    String newValue = '',
  }) async {
    final auth = AuthService();
    final user = auth.currentUser;
    final entry = ActivityLogEntry(
      userId: user?.id ?? '',
      userName: user?.fullName ?? (user?.username ?? 'System'),
      userRole: user?.role.name ?? '',
      category: category,
      action: action,
      entityType: entityType,
      entityId: entityId,
      entityName: entityName,
      detail: detail,
      oldValue: oldValue,
      newValue: newValue,
    );
    await _logActivity(entry);
  }

  /// Writes one activity row. Kept private so every caller goes through
  /// [logActivity], which stamps the signed-in user.
  ///
  /// An audit trail must never break the operation it is recording, so any
  /// failure here (an old database without the table, a locked file) is
  /// swallowed rather than thrown back at the cashier.
  Future<void> _logActivity(ActivityLogEntry entry) async {
    try {
      final db = await database;
      if (!await _tableExists(db, 'activity_log')) return;
      await db.insert('activity_log', entry.toMap());
    } catch (_) {
      // Never let auditing take down the sale/edit it is describing.
    }
  }

  Future<void> deleteExpense(String id) async {
    final db = await database;
    // The tombstone travels with the delete so an expense removed on one PC is
    // removed on the other too. Without it the mirror could only ever copy the
    // row back, and the expense would resurrect on the next pull — then the
    // totals the cashier reconciled against would not agree between machines.
    await db.transaction((txn) async {
      await txn.delete('expenses', where: 'id = ?', whereArgs: [id]);
      await _recordDeletion(txn, 'expenses', id);
    });
    BackupService.notifyTransaction('expense');
    await logActivity(
      category: 'Expenses',
      action: 'Expense deleted',
      entityType: 'expense',
      entityId: id,
      entityName: '',
      detail: 'Deleted an expense record',
      oldValue: id,
    );
  }

  /// Compute profit for a date range.
  /// Profit = Revenue − COGS − Expenses.
  /// COGS uses the cost price recorded on each sale line at the time of the
  /// sale (the FIFO-weighted batch cost), falling back to the product's
  /// current buying price only for older rows that have no recorded cost.
  Future<Map<String, dynamic>> getProfitReport(
    DateTime start,
    DateTime end,
  ) async {
    final sales = await getSalesByDateRange(start, end);
    final expenses = await getExpensesByDateRange(start, end);
    final wastageReport = await getWastageReport(start, end);
    final reload = await getReloadSummary(start, end);
    final refunds =
        await _refundSummary(start.toIso8601String(), end.toIso8601String());
    final refundPaid = refunds['loss'] as double;
    final refundRestock = refunds['restockValue'] as double;
    // Net effect on profit: money paid out, minus the cost value of the goods
    // that came back onto the shelf.
    final totalRefunds = refundPaid - refundRestock;

    final products = await getAllProducts();
    final productById = <String, Product>{
      for (final p in products) p.id: p,
    };

    double totalRevenue = 0;
    double totalCogs = 0;
    for (final sale in sales) {
      totalRevenue += sale.totalAmount;
      for (final item in sale.items) {
        // Reload lines are normal sales revenue, but their cost is tracked in
        // the reload ledger (bought batch cost). Exclude them here and apply
        // reload cost once below so reload margin is counted exactly once.
        if (item.productId.startsWith('reload:')) continue;
        final unitCost = item.costPrice > 0
            ? item.costPrice
            : (productById[item.productId]?.buyingPrice ?? 0.0);
        // `lineCost` uses the stock the line consumed, so a loose break-bulk
        // line is costed at a fraction of the box, not the whole box.
        totalCogs +=
            item.costPrice > 0 ? item.lineCost : unitCost * item.quantity;
      }
    }

    final totalExpenses = expenses.fold<double>(0, (sum, e) => sum + e.amount);
    final totalWastage = wastageReport['totalLoss'] as double;
    final reloadProfit = reload['profit'] as double;
    final reloadSoldValue = reload['soldValue'] as double;
    final reloadCost = reloadSoldValue - reloadProfit;
    final totalSupplierReturns = await getSupplierReturnsTotal(
      start.toIso8601String(),
      end.toIso8601String(),
    );
    // Revenue includes reload sales; include reload cost in COGS so reload
    // margin is counted once (not added again as separate income).
    final grossProfit = totalRevenue - totalCogs - reloadCost;
    // One honest bottom line: bills, minus the cost of what sold (including
    // reload cost), minus expenses, wastage and refunds paid out, plus the
    // value of any goods returned to suppliers.
    final netProfit = grossProfit -
        totalExpenses -
        totalWastage -
        totalRefunds +
        totalSupplierReturns;

    return {
      'totalRevenue': totalRevenue,
      'totalCogs': totalCogs,
      'grossProfit': grossProfit,
      'totalExpenses': totalExpenses,
      'expenses': expenses,
      'totalWastage': totalWastage,
      'wastages': wastageReport['wastages'],
      'totalRefunds': totalRefunds,
      'refundPaid': refundPaid,
      'refundRestock': refundRestock,
      'reloadProfit': reloadProfit,
      'reloadSoldValue': reload['soldValue'],
      'totalSupplierReturns': totalSupplierReturns,
      'netProfit': netProfit,
    };
  }

  // ============== LAN DATA MIRROR ==============
  //
  // Every terminal keeps its own copy of the shop's data so it can keep selling
  // (and reporting) when the WiFi drops. This is the shared contract that keeps
  // those copies identical:
  //
  //   * the server publishes changed rows — bills, expenses, wastage, reload
  //     cards, refunds, repack runs, goods received, purchase orders and
  //     supplier payments — and every client pulls them,
  //   * a client pushes its own new rows back up, so the server's reports and
  //     stock count what that till did too.
  //
  // Stock is the one thing a row cannot carry: a bill must move FIFO batches,
  // not just a number. So the *server* stays the single owner of stock and a
  // client sends "this product moved by -2" deltas instead of absolute
  // quantities (see [applyStockDeltas]). That way a bill the server rang up in
  // the same second is never clobbered by a stale figure from the other PC.

  /// Fingerprint of every table the mirror carries.
  ///
  /// Terminals compare this before pulling, so an idle link costs one tiny
  /// request — the same trick the catalog sync uses to keep WiFi usage near
  /// zero. The row count, a money sum (* amount edits) and the newest date
  /// together catch new, edited and deleted rows, not just new ones.
  Future<String> financialRevision() async {
    final db = await database;
    final parts = <String>[];
    for (final spec in _mirrorTables) {
      if (spec.parentTable != null) continue; // covered by its parent's stamp
      final sum =
          spec.sumColumn == null ? '0' : 'COALESCE(SUM(${spec.sumColumn}), 0)';
      final rows = await db.rawQuery(
        'SELECT COUNT(*) c, $sum s, MAX(${spec.dateExpr}) m FROM ${spec.table}',
      );
      final row = rows.isEmpty ? const <String, Object?>{} : rows.first;
      parts.add(
        '${spec.table}=${row['c'] ?? 0}:${row['s'] ?? 0}:${row['m'] ?? ''}',
      );
    }
    // The reset token leads the string so a terminal can spot "the admin wiped
    // the reports" before it decides the data is unchanged.
    final reset = await getSyncMeta(_reportsResetKey) ?? '';
    return 'r$reset|${parts.join('|')}';
  }

  // ---------------- Sync bookkeeping ----------------

  static const String _reportsResetKey = 'reports_reset_at';

  /// Small key/value store for cross-machine bookkeeping. Created on demand so
  /// no schema migration is needed.
  Future<void> _ensureSyncMeta(Database db) async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS sync_meta ('
      'key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
  }

  Future<String?> getSyncMeta(String key) async {
    final db = await database;
    await _ensureSyncMeta(db);
    final rows = await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  Future<void> setSyncMeta(String key, String value) async {
    final db = await database;
    await _ensureSyncMeta(db);
    await db.insert(
      'sync_meta',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ---------------- Catalogue edits from a client ----------------

  /// Whether this PC remembers its item edits so they can be sent to the host.
  ///
  /// The mirror deliberately never ships product rows back down and only ships
  /// *new* ones up (its clock is `createdAt`), so an edit made on a terminal —
  /// a new photo, a corrected price, a renamed item — would stay stuck on that
  /// machine for ever without this queue. On the host the edit is already in
  /// the authoritative copy, so [NetworkProvider] switches the queue off there
  /// and it cannot grow without bound.
  bool queueProductEditsForSync = true;

  Future<void> _ensureCatalogEdits(Database db) async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS catalog_edits ('
      'id TEXT PRIMARY KEY, editedAt TEXT NOT NULL)',
    );
  }

  /// Remembers that an item's details were edited on this PC.
  Future<void> queueProductEdit(String id) async {
    if (!queueProductEditsForSync) return;
    final db = await database;
    await _ensureCatalogEdits(db);
    await db.insert(
      'catalog_edits',
      {'id': id, 'editedAt': DateTime.now().toIso8601String()},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    // A standalone PC never drains this queue, so keep it bounded: the oldest
    // edits are the ones a shop has least reason to still care about.
    await db.execute(
      'DELETE FROM catalog_edits WHERE id NOT IN '
      '(SELECT id FROM catalog_edits ORDER BY editedAt DESC LIMIT 200)',
    );
  }

  /// Product ids whose edits still have to reach the host, oldest first.
  Future<List<String>> pendingCatalogProductEdits() async {
    final db = await database;
    if (!await _tableExists(db, 'catalog_edits')) return const [];
    final rows = await db.query('catalog_edits', orderBy: 'editedAt');
    return rows.map((row) => row['id'] as String).toList();
  }

  /// Forgets the queued edits once the host has taken them.
  Future<void> clearCatalogProductEdits(List<String> ids) async {
    if (ids.isEmpty) return;
    final db = await database;
    if (!await _tableExists(db, 'catalog_edits')) return;
    await db.delete(
      'catalog_edits',
      where: 'id IN (${ids.map((_) => '?').join(',')})',
      whereArgs: ids,
    );
  }

  /// Full product rows for [ids] — exactly what a terminal sends to the host
  /// so its edits land there.
  Future<List<Map<String, dynamic>>> productRowsByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final db = await database;
    final rows = await db.query(
      'products',
      where: 'id IN (${ids.map((_) => '?').join(',')})',
      whereArgs: ids,
    );
    return rows.map((row) => Map<String, dynamic>.from(row)).toList();
  }

  /// Merges item details edited on another PC, keeping this PC's stock.
  ///
  /// Quantities never travel inside a product row: they belong to the machine
  /// that moved the goods and ride the stock-delta sync instead. So the merge
  /// takes the catalogue fields (photo, name, prices, category, barcode…) and
  /// deliberately leaves `quantity` alone. Returns how many rows changed.
  Future<int> mergeCatalogProducts(List<Map<String, dynamic>> rows) async {
    if (rows.isEmpty) return 0;
    final db = await database;
    var applied = 0;
    await db.transaction((txn) async {
      // Same column whitelist the mirror uses: the two PCs can briefly run
      // different builds, and a row carrying a column this one lacks would
      // otherwise abort the whole batch.
      final cols = await _columnsIn(txn, 'products');
      for (final row in rows) {
        try {
          if (await _mergeProductDetails(txn, row, cols)) applied++;
        } catch (_) {
          // A malformed row (a barcode already used by another item, say) must
          // never stop the remaining edits from landing.
        }
      }
    });
    return applied;
  }

  /// Applies one incoming product row's details onto the local copy.
  ///
  /// Newest stamp wins, compared on [Product.catalogUpdatedAt] (falling back to
  /// `updatedAt` for rows written by an older build). Returns true when the row
  /// was actually written.
  Future<bool> _mergeProductDetails(
    DatabaseExecutor txn,
    Map<String, dynamic> row,
    Set<String> columns,
  ) async {
    final id = row['id'] as String?;
    if (id == null || id.isEmpty) return false;
    final existing = await txn.query(
      'products',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (existing.isEmpty) return false;

    // The incoming edit's stamp, falling back to `updatedAt` for a row sent by
    // a build that predates the catalogue column (its edit still stamps
    // `updatedAt`, so that is the best it can offer).
    String incomingStampOf(Map<String, dynamic> map) {
      final catalogue = map['catalogUpdatedAt'] as String?;
      if (catalogue != null && catalogue.isNotEmpty) return catalogue;
      return map['updatedAt'] as String? ?? '';
    }

    // Our own stamp. Falls back to `createdAt` rather than `updatedAt` on
    // purpose: `updatedAt` moves on every sale, so comparing against it would
    // let an ordinary sale made a second after the edit look like the newer
    // copy and silently throw the edit away — the exact bug this merge exists
    // to fix. An item that has never been catalogued-edited here has no stamp
    // of its own, so any real edit outranks it.
    String localStampOf(Map<String, dynamic> map) {
      final catalogue = map['catalogUpdatedAt'] as String?;
      if (catalogue != null && catalogue.isNotEmpty) return catalogue;
      return map['createdAt'] as String? ?? '';
    }

    if (incomingStampOf(row).compareTo(localStampOf(existing.first)) <= 0) {
      // The other PC's copy is no newer than ours: nothing to take.
      return false;
    }

    // `quantity` is left out on purpose — stock rides the delta sync, never a
    // product row — and the rest is column-safe, so older clients (whose rows
    // lack a column or two) cannot break the merge.
    final patch = <String, dynamic>{};
    const editable = [
      'name',
      'barcode',
      'categoryId',
      'buyingPrice',
      'sellingPrice',
      'expiryDate',
      'supplierId',
      'reorderLevel',
      'imagePath',
      'soldByWeight',
      'piecesPerBox',
      'singlePrice',
      'createdAt',
    ];
    for (final column in editable) {
      if (!columns.contains(column)) {
        continue; // Local table lacks it (older build).
      }
      if (!row.containsKey(column)) continue;
      var value = row[column];
      // The bool columns are stored as 0/1; a hand-built or older payload can
      // carry a real bool, which SQLite would reject.
      if (column == 'soldByWeight' && value is bool) value = value ? 1 : 0;
      patch[column] = value;
    }
    // Keep whichever touch time is the later one: `updatedAt` moves on every
    // sale, so the incoming edit can be newer as a *catalogue* change while
    // still being older than the last sale of that item, and stamping the row
    // backwards would dent the fingerprint every terminal keys off.
    final local = existing.first;
    final localTouched = local['updatedAt'] as String? ?? '';
    final incomingTouched = incomingStampOf(row);
    if (columns.contains('updatedAt')) {
      patch['updatedAt'] = incomingTouched.compareTo(localTouched) > 0
          ? incomingTouched
          : localTouched;
    }
    if (columns.contains('catalogUpdatedAt')) {
      patch['catalogUpdatedAt'] =
          row['catalogUpdatedAt'] ?? incomingStampOf(row);
    }
    await txn.update('products', patch, where: 'id = ?', whereArgs: [id]);
    return true;
  }

  /// The moment the reports were last wiped, or null if never.
  Future<String?> reportsResetAt() => getSyncMeta(_reportsResetKey);

  /// Wipes the report/ledger history — bills, expenses, wastage and reload
  /// cards — and NOTHING else.
  ///
  /// Deliberately leaves products, categories, customers, images, batches and
  /// current stock quantities untouched: owners use this to clear test/opening
  /// figures and start trading from zero without re-entering the catalogue. It
  /// also stamps [reportsResetAt] so the other machine clears its own mirrored
  /// copy instead of pulling the deleted rows back in.
  Future<Map<String, int>> clearFinancialHistory() async {
    final db = await database;
    var sales = 0;
    var expenses = 0;
    var wastages = 0;
    var reloadCards = 0;
    var bagUsage = 0;
    await db.transaction((txn) async {
      sales = await txn.delete('sales');
      expenses = await txn.delete('expenses');
      wastages = await txn.delete('wastages');
      reloadCards = await txn.delete('reload_cards');
      // The daily sold / shop-use bag ledger is part of the reports; the bag
      // tiers and their stock stay untouched.
      bagUsage = await txn.delete('shopping_bag_usage');
    });
    await setSyncMeta(_reportsResetKey, DateTime.now().toIso8601String());
    BackupService.notifyTransaction('reset-reports');
    return {
      'sales': sales,
      'expenses': expenses,
      'wastages': wastages,
      'reload_cards': reloadCards,
      'shopping_bag_usage': bagUsage,
    };
  }

  /// Rows each mirrored table has written at or after [since].
  ///
  /// Sales fall back to the last 7 days when [since] is null (a bill table can
  /// grow for years); every other table is small, so a brand-new terminal gets
  /// all of it and its reports and history are complete from the first sync.
  ///
  /// Returned as raw database maps: `sales.items` and the GRN/order `items` are
  /// JSON *strings* in the schema and must stay that way, so the receiving
  /// terminal can insert them verbatim without re-encoding.
  /// The table names the LAN mirror ships (see [_mirrorTables]).
  ///
  /// The server's push handler uses this to tell a row from a *newer* client's
  /// table it does not know (which it must skip) apart from a row it genuinely
  /// failed to store — otherwise the client would retry the unknown rows
  /// forever.
  static Set<String> get mirrorTableNames =>
      {for (final spec in _mirrorTables) spec.table};

  Future<Map<String, dynamic>> mirrorRowsSince(
    DateTime? since, {
    bool forPush = true,
  }) async {
    final db = await database;
    final out = <String, dynamic>{};

    for (final spec in _mirrorTables) {
      // Push-only tables are contributed upward by a terminal; the server
      // already ships its authoritative copy down through the catalog pull.
      if (!forPush && spec.pushOnly) continue;
      List<Map<String, dynamic>> maps;
      if (spec.parentTable != null) {
        final parent = _mirrorSpec(spec.parentTable!)!;
        if (since == null) {
          maps = await db.rawQuery('SELECT * FROM ${spec.table}');
        } else {
          maps = await db.rawQuery(
            'SELECT * FROM ${spec.table} WHERE ${spec.parentColumn} IN '
            '(SELECT id FROM ${spec.parentTable} WHERE (${parent.dateExpr}) >= ?)',
            [since.toIso8601String()],
          );
        }
      } else {
        final cutoff = since ??
            (spec.table == 'sales'
                ? DateTime.now().subtract(const Duration(days: 7))
                : null);
        maps = await db.query(
          spec.table,
          where: cutoff == null ? null : '(${spec.dateExpr}) >= ?',
          whereArgs: cutoff == null ? null : [cutoff.toIso8601String()],
          orderBy: spec.dateExpr,
        );
      }
      out[spec.table] = maps.map((e) => Map<String, dynamic>.from(e)).toList();
    }
    return out;
  }

  /// Merges mirrored rows coming from the other machine.
  ///
  /// Insert-or-replace by primary key, and deliberately nothing else: stock is
  /// never touched here. Quantities ride [applyStockDeltas] instead, so a bill
  /// arriving twice — or a row that came *from* this machine in the first
  /// place — can never double-count a movement.
  Future<int> applyMirror(Map<String, dynamic> tables) async {
    final db = await database;
    var applied = 0;

    await db.transaction((txn) async {
      for (final spec in _mirrorTables) {
        final rows = tables[spec.table];
        if (rows is! List) continue;
        // Only insert columns this build's table actually has. The two PCs can
        // briefly run different versions (or sit either side of a migration),
        // and a row carrying a column the local table lacks would otherwise be
        // rejected — then silently lost, because the sync still marked the
        // revision as applied (see _syncFinancials in network_provider).
        final cols = await _columnsIn(txn, spec.table);
        for (final raw in rows) {
          if (raw is! Map) continue;
          final row = Map<String, dynamic>.from(raw)
            ..removeWhere((key, _) => !cols.contains(key));
          if (row['id'] == null) continue;
          if (spec.table == 'mirror_deletions') {
            // Keep the tombstone — storing it is what lets a deletion that
            // arrived from a terminal keep travelling on to the others — then
            // remove the row it names. Only tables this build mirrors a
            // contribution for are honoured, so a pushed row can never delete
            // arbitrary local data.
            final targetId = row['targetId'];
            final target = _deletableTables[row['tableName']];
            try {
              await txn.insert(
                'mirror_deletions',
                row,
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
              if (target != null && targetId is String && targetId.isNotEmpty) {
                await txn.delete(
                  target,
                  where: 'id = ?',
                  whereArgs: [targetId],
                );
              }
              applied++;
            } catch (_) {
              // A malformed tombstone must never abort the whole mirror.
            }
            continue;
          }
          try {
            if (spec.table == 'product_batches') {
              // A batch lot can be pushed from either PC. When it already
              // exists here, refresh only its metadata (expiry date, prices,
              // batch number, notes) and KEEP the local quantities: each
              // terminal moves its own FIFO layers, so the other machine's
              // remaining-quantity figure must never overwrite ours.
              final existing = await txn.query(
                'product_batches',
                columns: ['id', 'updatedAt'],
                where: 'id = ?',
                whereArgs: [row['id']],
                limit: 1,
              );
              if (existing.isNotEmpty) {
                // Keep the later edit stamp: an older incoming `updatedAt`
                // must never roll the sync clock back and hide this machine's
                // newer expiry edit from the other PC.
                final localStamp = existing.first['updatedAt'] as String? ?? '';
                final incomingStamp = (row['updatedAt'] as String?) ??
                    (row['createdAt'] as String?) ??
                    (row['receivedDate'] as String?) ??
                    '';
                final mergedStamp = incomingStamp.compareTo(localStamp) > 0
                    ? incomingStamp
                    : localStamp;
                await txn.update(
                  'product_batches',
                  {
                    'productId': row['productId'],
                    'batchNumber': row['batchNumber'],
                    'price': row['price'],
                    'sellingPrice': row['sellingPrice'],
                    'expiryDate': row['expiryDate'],
                    'supplierId': row['supplierId'],
                    'notes': row['notes'] ?? '',
                    'receivedDate': row['receivedDate'],
                    'updatedAt': mergedStamp.isEmpty ? null : mergedStamp,
                  },
                  where: 'id = ?',
                  whereArgs: [row['id']],
                );
                applied++;
                continue;
              }
            }
            if (spec.table == 'products') {
              // A product can be created or edited on either PC (the office
              // laptop while the counter is busy, or the counter itself). When
              // it already exists here, refresh only its metadata and KEEP the
              // local quantity: stock is owned by the machine that rang up the
              // sale, and every movement travels separately as a delta (see
              // [applyStockDeltas]), so the other PC's on-hand figure must never
              // overwrite ours.
              final existing = await txn.query(
                'products',
                columns: ['id', 'updatedAt'],
                where: 'id = ?',
                whereArgs: [row['id']],
                limit: 1,
              );
              if (existing.isNotEmpty) {
                final localStamp = existing.first['updatedAt'] as String? ?? '';
                final incomingStamp = (row['updatedAt'] as String?) ??
                    (row['createdAt'] as String?) ??
                    '';
                if (incomingStamp.compareTo(localStamp) <= 0) {
                  // Older than what we already have: nothing new to learn, but
                  // count it applied so the sender does not retry it forever.
                  applied++;
                  continue;
                }
                // Everything except the on-hand quantity. 'quantity' is dropped
                // deliberately; the rest is column-safe because `row` was already
                // filtered to the columns this build's table has.
                final patch = Map<String, dynamic>.from(row)
                  ..remove('quantity')
                  ..['updatedAt'] = incomingStamp;
                await txn.update(
                  'products',
                  patch,
                  where: 'id = ?',
                  whereArgs: [row['id']],
                );
                applied++;
                continue;
              }
            }
            if (spec.table == 'categories') {
              // Never let a category from the other PC replace a same-named one
              // created here: SQLite's REPLACE would delete the row carrying
              // that name, orphaning this machine's products. The catalog pull
              // keeps the local row in exactly the same case.
              final clash = await txn.query(
                'categories',
                columns: ['id'],
                where: 'name = ? AND id <> ?',
                whereArgs: [row['name'], row['id']],
                limit: 1,
              );
              if (clash.isNotEmpty) {
                applied++; // Keep local; do not retry forever.
                continue;
              }
            }
            if (spec.table == 'reload_cards') {
              // Both PCs may correct a bought reload in place. The later stamp
              // wins: an older edit arriving from the other machine must not
              // roll back the newer one already made here, which the blanket
              // REPLACE below would otherwise do without a word.
              final existing = await txn.query(
                'reload_cards',
                columns: ['id', 'createdAt', 'usedAt', 'updatedAt'],
                where: 'id = ?',
                whereArgs: [row['id']],
                limit: 1,
              );
              if (existing.isNotEmpty &&
                  _reloadStamp(row).compareTo(_reloadStamp(existing.first)) <=
                      0) {
                // Already the newer copy here; counted so the sender does not
                // retry it for ever.
                applied++;
                continue;
              }
            }
            await txn.insert(
              spec.table,
              row,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            applied++;
          } catch (_) {
            // One malformed row must never abort the whole mirror.
          }
        }
      }
    });

    if (applied > 0) {
      BackupService.notifyTransaction('mirror');
    }
    return applied;
  }

  /// The column names of [table] in this database, used to drop incoming mirror
  /// columns this build's schema does not have yet.
  Future<Set<String>> _columnsIn(DatabaseExecutor txn, String table) async {
    final info = await txn.rawQuery('PRAGMA table_info($table)');
    return <String>{for (final c in info) c['name'] as String};
  }

  /// Applies the stock movements another terminal made, as *deltas*.
  ///
  /// The client sends "product X moved by -2" rather than an absolute number,
  /// so a bill the server rang up in the same second is never overwritten by a
  /// stale figure from the other PC. The server stays the single writer of the
  /// batch layers; only the product's on-hand total moves here.
  Future<int> applyStockDeltas(
    List<Map<String, dynamic>> deltas, {
    List<String>? appliedIds,
  }) async {
    if (deltas.isEmpty) return 0;
    final db = await database;
    final now = DateTime.now().toIso8601String();
    var applied = 0;

    await db.transaction((txn) async {
      for (final delta in deltas) {
        final id = delta['id'] as String?;
        final amount = (delta['delta'] as num?)?.toDouble() ?? 0;
        if (id == null || id.isEmpty || amount == 0) continue;
        final rows = await txn.query(
          'products',
          columns: ['quantity'],
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (rows.isEmpty) continue;
        final current = (rows.first['quantity'] as num?)?.toDouble() ?? 0;
        var next = current + amount;
        if (next < 0) next = 0;
        await txn.update(
          'products',
          {'quantity': next, 'updatedAt': now},
          where: 'id = ?',
          whereArgs: [id],
        );
        applied++;
        appliedIds?.add(id);
      }
    });

    if (applied > 0) {
      BackupService.notifyTransaction('stock mirror');
    }
    return applied;
  }

  /// Whole-shop profit and loss for a date range.
  ///
  /// Every part of the business is included so the owner sees one honest
  /// number: billing (sales, discounts, cost of the goods sold), goods
  /// received from suppliers, wastage, refunds, running expenses, money paid
  /// to suppliers and what is still owed to them.
  Future<Map<String, dynamic>> getBusinessProfitLoss(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final fromIso = start.toIso8601String();
    final toIso = end.toIso8601String();

    // ---- Billing -------------------------------------------------------
    final products = await getAllProducts();
    final costById = <String, double>{
      for (final p in products) p.id: p.buyingPrice.toDouble(),
    };

    final saleRows = await db.query(
      'sales',
      where: 'saleDate >= ? AND saleDate <= ?',
      whereArgs: [fromIso, toIso],
    );

      double revenue = 0.0;
      double discounts = 0.0;
      var cogs = 0.0;
      var itemsSold = 0.0;
      var cashSales = 0.0;
      var cardSales = 0.0;
      var splitSales = 0.0;

    for (final row in saleRows) {
      final total = (row['totalAmount'] as num?)?.toDouble() ?? 0;
      revenue += total;
      discounts += (row['totalDiscount'] as num?)?.toDouble() ?? 0;
      // Cash is what the till keeps: the bill total minus the card part. The
      // gross note tendered would overstate it by the change handed back.
      final cash = (row['cashAmount'] as num?)?.toDouble() ?? 0;
      final card = (row['cardAmount'] as num?)?.toDouble() ?? 0;
      if (cash > 0 || card > 0) {
        final kept = total - card;
        cashSales += kept > 0 ? kept : 0;
        cardSales += card;
      } else {
        final method = ((row['paymentMethod'] as String?) ?? '').toLowerCase();
        if (method.contains('cash')) {
          cashSales += total;
        } else if (method.contains('card')) {
          cardSales += total;
        }
      }

      final items = row['items'];
      if (items is String) {
        try {
          final decoded = jsonDecode(items) as List;
          for (final raw in decoded) {
            final item = (raw as Map).map(
              (key, value) => MapEntry(key.toString(), value),
            );
            final productId = item['productId']?.toString() ?? '';
            final qty = (item['quantity'] as num?)?.toDouble() ?? 0;
            final cost = (item['costPrice'] as num?)?.toDouble() ?? 0;
            // A reload line is booked at its own price on purpose: its margin
            // is counted separately below (reloadProfit), so it is not a cost
            // of goods here at all.
            if (productId.startsWith('reload:')) {
              itemsSold += qty;
              continue;
            }
            // The unit printed on the bill is the box price for a break-bulk
            // product; a loose line took only a fraction of a box, so the stock
            // it consumed — not the piece count — is what it cost.
            final piecesPerBox = (item['piecesPerBox'] as num?)?.toInt() ?? 1;
            final isLoose = item['loose'] == true;
            final stockQty =
                isLoose && piecesPerBox > 0 ? qty / piecesPerBox : qty;
            final unitCost = cost > 0 ? cost : (costById[productId] ?? 0);
            itemsSold += qty;
              cogs += unitCost * stockQty;
          }
        } catch (_) {
          // A single unreadable bill must never break the whole report.
        }
      }
    }

    final bills = saleRows.length;

    // ---- Refunds (money only leaves on a processed refund) --------------
    final refundSummary = await _refundSummary(fromIso, toIso);
    final refundPaid = refundSummary['loss'] as double;
    // The goods that came back are worth what the shop paid for them, so only
    // the part of the payout that is not returned as stock is a real loss.
    final refundRestock = refundSummary['restockValue'] as double;
    final refundLoss = refundPaid - refundRestock;
    final refundPending = refundSummary['pending'] as double;
    final refundProcessedCount = refundSummary['count'] as int;
    final refundPendingCount = refundSummary['pendingCount'] as int;

    // ---- Wastage -------------------------------------------------------
    final wasteRows = await db.query(
      'wastages',
      where: 'wastageDate >= ? AND wastageDate <= ?',
      whereArgs: [fromIso, toIso],
    );
    var wastageLoss = 0.0;
    var wastageUnits = 0.0;
    for (final row in wasteRows) {
      wastageLoss += (row['lossValue'] as num?)?.toDouble() ?? 0;
      wastageUnits += (row['quantity'] as num?)?.toDouble() ?? 0;
    }

    // Money handed back to a customer comes OFF the sales revenue, and the
    // goods that came back come OFF the cost of goods sold. Both are done here
    // so every revenue figure in the app means the same thing: **the money the
    // shop actually took**. A bill keeps its original total (the customer can
    // still see what they bought), and the refund is what brings the day down.
    final revenueGross = revenue;
    final cogsGrossVal = cogs;
    var revenueNet = revenueGross - refundPaid;
    var cogsNet = cogsGrossVal - refundRestock;
    if (revenueNet < 0) revenueNet = 0;
    if (cogsNet < 0) cogsNet = 0;
    final reloadSummary = await getReloadSummary(start, end);
    final reloadProfit = reloadSummary['profit'] as double;
    final reloadSoldValue = reloadSummary['soldValue'] as double;
    final reloadSoldCount = reloadSummary['count'] as int;
    final reloadCost = reloadSoldValue - reloadProfit;
    // Revenue includes reload sales; include reload cost in COGS so reload
    // margin is counted once (not added again as separate income).
    final cogsNetWithReload = cogsNet + reloadCost;
    final grossProfit = revenueNet - cogsNetWithReload;
    final grossProfitGross = revenueGross - cogsGrossVal - reloadCost;

    // ---- Shopping bags (sold vs shop use, separate section) -------------
    final bagUsageSummary = await getShoppingBagSummary(start, end);
    // A bundle sold ON A BILL (the POS bag picker, or "Make the bill" in the
    // Shopping Bags section) already has its money in `revenue` and its cost in
    // `cogs`. Only bundles moved with no bill behind them — the ledger-only
    // sells — may be added to income here, or the very same sale would be
    // counted twice.
    var bagSoldOffBillValue = 0.0;
    var bagSoldOffBillCost = 0.0;
    final bagOffBillRows = await db.query(
      'shopping_bag_usage',
      where: "type = 'customer_sell' AND (saleId = '' OR saleId IS NULL) "
          'AND createdAt >= ? AND createdAt <= ?',
      whereArgs: [fromIso, toIso],
    );
    for (final row in bagOffBillRows) {
      bagSoldOffBillValue += (row['value'] as num?)?.toDouble() ?? 0;
      bagSoldOffBillCost += ((row['bagCost'] as num?)?.toDouble() ?? 0) *
          ((row['quantity'] as num?)?.toDouble() ?? 0);
    }

    // ---- Expenses ------------------------------------------------------
    final expenseRows = await db.query(
      'expenses',
      where: 'expenseDate >= ? AND expenseDate <= ?',
      whereArgs: [fromIso, toIso],
    );
    var expenseTotal = 0.0;
    final expenseByCategory = <String, double>{};
    // Expenses entered where they do not belong hide the shop's real result.
    // A wholesale stock buy (Rs 40,000 of apples) typed in as an "Other"
    // expense looks like a same-day loss. These are only *flagged* for the
    // owner to review - nothing is moved out of the expense books here.
    final largeOtherExpenses = <Map<String, dynamic>>[];
    var largeOtherExpenseTotal = 0.0;
    for (final row in expenseRows) {
      final amount = (row['amount'] as num?)?.toDouble() ?? 0;
      final category = (row['category'] as String? ?? '').trim().isEmpty
          ? 'Other'
          : (row['category'] as String).trim();
      expenseTotal += amount;
      expenseByCategory[category] = (expenseByCategory[category] ?? 0) + amount;
      if (category.toLowerCase() == 'other' && amount >= 5000) {
        largeOtherExpenses.add({
          'id': row['id'],
          'description': row['description'],
          'amount': amount,
          'paidTo': row['paidTo'],
          'expenseDate': row['expenseDate'],
        });
        largeOtherExpenseTotal += amount;
      }
    }
    largeOtherExpenses.sort(
        (a, b) => (b['amount'] as double).compareTo(a['amount'] as double));

    // ---- Goods received (stock bought) ---------------------------------
    final grnRows = await db.query(
      'goods_received_notes',
      where: 'receivedDate >= ? AND receivedDate <= ?',
      whereArgs: [fromIso, toIso],
    );
    var purchaseTotal = 0.0;
    for (final row in grnRows) {
      purchaseTotal += (row['total'] as num?)?.toDouble() ?? 0;
    }

    // ---- Supplier payments (cash / cheque out) -------------------------
    final paymentRows = await db.query(
      'supplier_payments',
      where: 'paymentDate >= ? AND paymentDate <= ?',
      whereArgs: [fromIso, toIso],
    );
    var supplierPaid = 0.0;
    var supplierPaidCash = 0.0;
    var supplierPaidCheque = 0.0;
    for (final row in paymentRows) {
      final amount = (row['amount'] as num?)?.toDouble() ?? 0;
      final method = (row['method'] as String? ?? '').toLowerCase();
      supplierPaid += amount;
      if (method.contains('cheq')) {
        supplierPaidCheque += amount;
      } else {
        supplierPaidCash += amount;
      }
    }

    // ---- Supplier returns (goods sent back; value is a credit) ----------
    final returnRows = await db.query(
      'supplier_returns',
      where: 'returnDate >= ? AND returnDate <= ?',
      whereArgs: [fromIso, toIso],
    );
    var supplierReturnsValue = 0.0;
    for (final row in returnRows) {
      supplierReturnsValue += (row['total'] as num?)?.toDouble() ?? 0;
    }

    // ---- Money still owed to suppliers ---------------------------------
    var supplierOutstanding = 0.0;
    try {
      final suppliers = await getAllSuppliers(includeInactive: true);
      for (final supplier in suppliers) {
        supplierOutstanding += await getSupplierOutstanding(supplier.id);
      }
    } catch (_) {}

    // ---- Stock on hand -------------------------------------------------
    var stockValue = 0.0;
    var stockItems = 0;
    for (final p in products) {
      if (p.quantity > 0) {
        stockItems++;
        stockValue += p.buyingPrice * p.quantity;
      }
    }

    final bagUsedCost = (bagUsageSummary['usedCost'] as num?)?.toDouble() ?? 0;
    // The refund is already netted out of the two figures above: the money
    // handed back comes off `revenueNet` and the goods that came back come off
    // `cogsNet`. Deducting `refundLoss` and the gross `cogs` here as well would
    // take the same money off the bottom line twice and show the shop a loss
    // where it made money. Only the costs that are still real costs of this
    // period are deducted here; `refundLoss` stays in the report as its own
    // line so the owner can still see what was refunded.
    final totalLoss = cogsNetWithReload +
        wastageLoss +
        expenseTotal +
        bagSoldOffBillCost +
        bagUsedCost;
    // Bulk bag sales that were NOT rung up on a bill live only in the bag
    // ledger, so their takings are added to income here; their cost sits in
    // totalLoss above. Bundles sold on a bill are already inside `revenue` and
    // `cogs`, so nothing is added for them a second time. Reload sales are
    // already inside `revenue`; their cost is included in `cogsNetWithReload`,
    // so reload margin is counted once. A supplier return is money that came
    // back from a supplier (the goods were already counted in an earlier GRN),
    // so it increases the bottom line too.
    final netProfit = revenueNet +
        supplierReturnsValue +
        bagSoldOffBillValue -
        totalLoss;

    return {
      'revenue': revenueNet,
      'revenueGross': revenueGross,
      'refundPaid': refundPaid,
      'refundRestock': refundRestock,
      'discounts': discounts,
      'cogs': cogsNetWithReload,
      'cogsGross': cogsGrossVal + reloadCost,
      'grossProfit': grossProfit,
      'grossProfitGross': grossProfitGross,
      'grossMarginPct': revenueNet > 0 ? (grossProfit / revenueNet) * 100 : 0.0,
      'bills': bills,
      'itemsSold': itemsSold,
      'cashSales': cashSales,
      'cardSales': cardSales,
      'splitSales': splitSales,
      'wastageLoss': wastageLoss,
      'wastageUnits': wastageUnits,
      'wastageCount': wasteRows.length,
      'refundLoss': refundLoss,
      'refundCount': refundProcessedCount,
      'refundPending': refundPending,
      'refundPendingCount': refundPendingCount,
      'reloadProfit': reloadProfit,
      'reloadSoldValue': reloadSoldValue,
      'reloadSoldCount': reloadSoldCount,
      'expenseTotal': expenseTotal,
      'expenseCount': expenseRows.length,
      'expenseByCategory': expenseByCategory,
      'largeOtherExpenses': largeOtherExpenses,
      'largeOtherExpenseTotal': largeOtherExpenseTotal,
      'purchaseTotal': purchaseTotal,
      'purchaseCount': grnRows.length,
      'supplierPaid': supplierPaid,
      'supplierPaidCount': paymentRows.length,
      'supplierPaidCash': supplierPaidCash,
      'supplierPaidCheque': supplierPaidCheque,
      'supplierOutstanding': supplierOutstanding,
      'supplierReturnsValue': supplierReturnsValue,
      'supplierReturnsCount': returnRows.length,
      'stockValue': stockValue,
      'stockItems': stockItems,
      'productCount': products.length,
      'bagSoldQty': bagUsageSummary['soldQty'],
      'bagSoldValue': bagUsageSummary['soldValue'],
      'bagSoldCost': bagUsageSummary['soldCost'],
      'bagUsedQty': bagUsageSummary['usedQty'],
      'bagUsedValue': bagUsageSummary['usedValue'],
      'bagUsedCost': bagUsageSummary['usedCost'],
      'bagRestockQty': bagUsageSummary['restockQty'],
      'netProfit': netProfit,
      'isLoss': netProfit < 0,
    };
  }

  // ============== WASTAGE ==============
  /// Records wastage/damage/spoilage: deducts the units from the product (and
  /// optionally the owning batch), writes a wastage record and logs stock
  /// history. The monetary loss is valued at cost — the units' batch cost when
  /// a batch is picked, otherwise the product's buying price. Returns null when
  /// the product can no longer be found (e.g. it was deleted meanwhile).
  Future<Wastage?> recordWastage({
    required String productId,
    required String productName,
    required double quantity,
    required String reason,
    String batchId = '',
    String batchNumber = '',
    String notes = '',
    String recordedBy = '',
    DateTime? wastageDate,
  }) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    Wastage? created;

    final ok = await db.transaction((txn) async {
      final productMaps = await txn.query(
        'products',
        where: 'id = ?',
        whereArgs: [productId],
      );
      if (productMaps.isEmpty) {
        return false;
      }
      final product = Product.fromMap(productMaps.first);

      var unitCost = product.buyingPrice;
      if (batchId.isNotEmpty) {
        final batchMaps = await txn.query(
          'product_batches',
          where: 'id = ?',
          whereArgs: [batchId],
        );
        if (batchMaps.isNotEmpty) {
          final batch = ProductBatch.fromMap(batchMaps.first);
          unitCost = batch.price > 0 ? batch.price : unitCost;
          final newBatchQty =
              (batch.quantity - quantity).clamp(0.0, double.infinity);
          await txn.update(
            'product_batches',
            {'quantity': newBatchQty},
            where: 'id = ?',
            whereArgs: [batch.id],
          );
        }
      }

      final newQty = (product.quantity - quantity).clamp(0.0, double.infinity);
      await txn.update(
        'products',
        {'quantity': newQty, 'updatedAt': now},
        where: 'id = ?',
        whereArgs: [product.id],
      );

      created = Wastage(
        productId: productId,
        productName: productName,
        quantity: quantity,
        reason: reason,
        lossValue: unitCost * quantity,
        batchId: batchId,
        batchNumber: batchNumber,
        notes: notes,
        recordedBy: recordedBy,
        wastageDate: wastageDate ?? DateTime.now(),
        updatedAt: DateTime.now(),
      );
      await txn.insert('wastages', created!.toMap());

      await txn.insert('stock_history', {
        'productId': productId,
        'productName': productName,
        'quantityChanged': -quantity,
        'reason': 'Wastage: $reason',
        'createdAt': now,
      });
      return true;
    });

    if (ok) {
      BackupService.notifyTransaction('wastage');
    }
    return ok ? created : null;
  }

  /// Edits an existing wastage record. A changed quantity moves stock by the
  /// difference (a bigger loss deducts more units, a smaller one puts units
  /// back), and the loss is re-valued at the same unit cost used when it was
  /// first recorded. Returns null when the row or its product has gone.
  Future<Wastage?> updateWastage({
    required String id,
    double? quantity,
    String? reason,
    String? notes,
    DateTime? wastageDate,
  }) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    Wastage? updated;

    final ok = await db.transaction((txn) async {
      final rows = await txn.query(
        'wastages',
        where: 'id = ?',
        whereArgs: [id],
      );
      if (rows.isEmpty) return false;
      final current = Wastage.fromMap(rows.first);

      final newQty = quantity ?? current.quantity;
      final delta = newQty - current.quantity;

      final productMaps = await txn.query(
        'products',
        where: 'id = ?',
        whereArgs: [current.productId],
      );
      if (productMaps.isEmpty) return false;
      final product = Product.fromMap(productMaps.first);
      var unitCost = product.buyingPrice;

      if (current.batchId.isNotEmpty) {
        final batchMaps = await txn.query(
          'product_batches',
          where: 'id = ?',
          whereArgs: [current.batchId],
        );
        if (batchMaps.isNotEmpty) {
          final batch = ProductBatch.fromMap(batchMaps.first);
          unitCost = batch.price > 0 ? batch.price : unitCost;
          if (delta != 0) {
            final newBatchQty =
                (batch.quantity - delta).clamp(0.0, double.infinity);
            await txn.update(
              'product_batches',
              {'quantity': newBatchQty, 'updatedAt': now},
              where: 'id = ?',
              whereArgs: [batch.id],
            );
          }
        }
      }

      if (delta != 0) {
        final newProductQty =
            (product.quantity - delta).clamp(0.0, double.infinity);
        await txn.update(
          'products',
          {'quantity': newProductQty, 'updatedAt': now},
          where: 'id = ?',
          whereArgs: [product.id],
        );
        await txn.insert('stock_history', {
          'productId': product.id,
          'productName': current.productName,
          'quantityChanged': -delta,
          'reason': 'Wastage corrected',
          'createdAt': now,
        });
      }

      updated = Wastage(
        id: current.id,
        productId: current.productId,
        productName: current.productName,
        quantity: newQty,
        reason: reason ?? current.reason,
        lossValue: unitCost * newQty,
        batchId: current.batchId,
        batchNumber: current.batchNumber,
        notes: notes ?? current.notes,
        recordedBy: current.recordedBy,
        wastageDate: wastageDate ?? current.wastageDate,
        createdAt: current.createdAt,
        updatedAt: DateTime.now(),
      );
      await txn.update(
        'wastages',
        updated!.toMap(),
        where: 'id = ?',
        whereArgs: [id],
      );
      return true;
    });

    if (ok) {
      BackupService.notifyTransaction('wastage');
    }
    return ok ? updated : null;
  }

  /// Removes a wastage record and puts its units back on the shelf (product and
  /// owning batch), so stock counts stay consistent with the correction.
  Future<bool> deleteWastage(String id) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    final ok = await db.transaction((txn) async {
      final rows = await txn.query(
        'wastages',
        where: 'id = ?',
        whereArgs: [id],
      );
      if (rows.isEmpty) return false;
      final current = Wastage.fromMap(rows.first);

      if (current.batchId.isNotEmpty) {
        final batchMaps = await txn.query(
          'product_batches',
          where: 'id = ?',
          whereArgs: [current.batchId],
        );
        if (batchMaps.isNotEmpty) {
          final batch = ProductBatch.fromMap(batchMaps.first);
          await txn.update(
            'product_batches',
            {
              'quantity': batch.quantity + current.quantity,
              'updatedAt': now,
            },
            where: 'id = ?',
            whereArgs: [batch.id],
          );
        }
      }

      final productMaps = await txn.query(
        'products',
        where: 'id = ?',
        whereArgs: [current.productId],
      );
      if (productMaps.isNotEmpty) {
        final product = Product.fromMap(productMaps.first);
        await txn.update(
          'products',
          {'quantity': product.quantity + current.quantity, 'updatedAt': now},
          where: 'id = ?',
          whereArgs: [product.id],
        );
        await txn.insert('stock_history', {
          'productId': product.id,
          'productName': current.productName,
          'quantityChanged': current.quantity,
          'reason': 'Wastage record removed',
          'createdAt': now,
        });
      }

      await txn.delete(
        'wastages',
        where: 'id = ?',
        whereArgs: [id],
      );
      return true;
    });

    if (ok) {
      BackupService.notifyTransaction('wastage');
    }
    return ok;
  }

  Future<List<Wastage>> getAllWastages() async {
    final db = await database;
    final maps = await db.query('wastages', orderBy: 'wastageDate DESC');
    return maps.map(Wastage.fromMap).toList();
  }

  /// Aggregated wastage report for a date range: total units wasted, total
  /// monetary loss (at cost), and breakdowns per reason and per product.
  Future<Map<String, dynamic>> getWastageReport(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final maps = await db.query(
      'wastages',
      where: 'wastageDate >= ? AND wastageDate <= ?',
      whereArgs: [start.toIso8601String(), end.toIso8601String()],
      orderBy: 'wastageDate DESC',
    );
    final wastages = maps.map(Wastage.fromMap).toList();

    var totalUnits = 0.0;
    double totalLoss = 0;
    final byReason = <String, double>{};
    final byProduct = <String, double>{};
    for (final w in wastages) {
      totalUnits += w.quantity;
      totalLoss += w.lossValue;
      byReason[w.reason] = (byReason[w.reason] ?? 0) + w.lossValue;
      byProduct[w.productName] = (byProduct[w.productName] ?? 0) + w.lossValue;
    }

    return {
      'start': start,
      'end': end,
      'wastages': wastages,
      'totalUnits': totalUnits,
      'totalLoss': totalLoss,
      'byReason': byReason,
      'byProduct': byProduct,
    };
  }

  Future<void> clearAllData() async {
    final db = await database;
    await db.delete('sales');
    await db.delete('products');
    await db.delete('users');
    await db.delete('stock_history');
    await db.delete('customers');
    await db.delete('suppliers');
    await db.delete('product_batches');
    await db.delete('refund_returns');
    await db.delete('purchase_orders');
    await db.delete('expenses');
    await db.delete('wastages');
    await db.delete('supplier_returns');
    await db.delete('shopping_bag_usage');
    await db.delete('shopping_bags');
  }

  Future<void> closeDatabase() async {
    final db = await database;
    await db.close();
    _database = null;
  }

  // ============== SUPPLIERS ==============
  Future<void> insertSupplier(Supplier supplier) async {
    final db = await database;
    await db.insert(
      'suppliers',
      supplier.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('supplier');
  }

  Future<List<Supplier>> getAllSuppliers({bool includeInactive = false}) async {
    final db = await database;
    final maps = includeInactive
        ? await db.query('suppliers', orderBy: 'isActive DESC, name ASC')
        : await db.query(
            'suppliers',
            where: 'isActive = ?',
            whereArgs: [1],
            orderBy: 'name ASC',
          );
    return maps.map(Supplier.fromMap).toList();
  }

  Future<Supplier?> getSupplierById(String id) async {
    final db = await database;
    final maps = await db.query('suppliers', where: 'id = ?', whereArgs: [id]);
    if (maps.isNotEmpty) {
      return Supplier.fromMap(maps.first);
    }
    return null;
  }

  Future<void> updateSupplier(Supplier supplier) async {
    final db = await database;
    // Bump the mirror clock on every edit (same as products/customers), so a
    // corrected phone number or payment term actually travels to the other PC
    // instead of quietly staying behind because updatedAt never moved.
    await db.update(
      'suppliers',
      supplier.copyWith(updatedAt: DateTime.now()).toMap(),
      where: 'id = ?',
      whereArgs: [supplier.id],
    );
    BackupService.notifyTransaction('supplier');
  }

  Future<void> deleteSupplier(String id) async {
    final db = await database;
    await db.delete('suppliers', where: 'id = ?', whereArgs: [id]);
    BackupService.notifyTransaction('supplier');
  }

  // ── Supplier payments ──────────────────────────────────────────

  Future<void> recordSupplierPayment(SupplierPayment payment) async {
    final db = await database;
    await db.insert('supplier_payments', payment.toMap());
    BackupService.notifyTransaction('supplier payment');
  }

  Future<void> deleteSupplierPayment(String paymentId) async {
    final db = await database;
    await db
        .delete('supplier_payments', where: 'id = ?', whereArgs: [paymentId]);
    BackupService.notifyTransaction('supplier payment');
  }

  Future<List<SupplierPayment>> getSupplierPayments(String supplierId) async {
    final db = await database;
    final maps = await db.query(
      'supplier_payments',
      where: 'supplierId = ?',
      whereArgs: [supplierId],
      orderBy: 'paymentDate DESC',
    );
    return maps.map(SupplierPayment.fromMap).toList();
  }

  Future<List<SupplierPayment>> getAllSupplierPayments() async {
    final db = await database;
    final maps =
        await db.query('supplier_payments', orderBy: 'paymentDate DESC');
    return maps.map(SupplierPayment.fromMap).toList();
  }

  /// What the shop still owes the supplier: total value of goods received
  /// (all GRNs) minus everything already paid by cash or cheque.
  Future<double> getSupplierOutstanding(String supplierId) async {
    final db = await database;
    final grnRows = await db.rawQuery(
      'SELECT COALESCE(SUM(total), 0) AS t FROM goods_received_notes WHERE supplierId = ?',
      [supplierId],
    );
    final payRows = await db.rawQuery(
      'SELECT COALESCE(SUM(amount), 0) AS t FROM supplier_payments WHERE supplierId = ?',
      [supplierId],
    );
    final returnRows = await db.rawQuery(
      // A return the supplier settled in goods is not a credit: the shop keeps
      // what it is owed (and keeps fresh stock), so it must not reduce the
      // balance here. See [SupplierReturn.replacement].
      'SELECT COALESCE(SUM(total), 0) AS t FROM supplier_returns '
      'WHERE supplierId = ? AND COALESCE(replacement, 0) = 0',
      [supplierId],
    );
    final received = (grnRows.first['t'] as num).toDouble();
    final paid = (payRows.first['t'] as num).toDouble();
    final returned = (returnRows.first['t'] as num).toDouble();
    // Goods the shop returned are credited: outstanding is what was received
    // minus what was paid minus what came back to the shelves.
    return received - paid - returned;
  }

  Future<double> getSupplierTotalReceived(String supplierId) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COALESCE(SUM(total), 0) AS t FROM goods_received_notes WHERE supplierId = ?',
      [supplierId],
    );
    return (rows.first['t'] as num).toDouble();
  }

  Future<double> getSupplierTotalPaid(String supplierId) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COALESCE(SUM(amount), 0) AS t FROM supplier_payments WHERE supplierId = ?',
      [supplierId],
    );
    return (rows.first['t'] as num).toDouble();
  }

  Future<double> getSupplierTotalReturned(String supplierId) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COALESCE(SUM(total), 0) AS t FROM supplier_returns WHERE supplierId = ?',
      [supplierId],
    );
    return (rows.first['t'] as num).toDouble();
  }

  /// Returns the next daily supplier-return number, e.g. SRN-20261011-0001.
  Future<String> getNextSupplierReturnNumber() async {
    final db = await database;
    final now = DateTime.now();
    final startOfDay = DateTime(now.year, now.month, now.day).toIso8601String();
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM supplier_returns WHERE returnDate >= ?',
      [startOfDay],
    );
    final count = rows.isNotEmpty ? (rows.first['c'] as int) : 0;
    String two(int n) => n.toString().padLeft(2, '0');
    final seq = (count + 1).toString().padLeft(4, '0');
    return 'SRN-${now.year}${two(now.month)}${two(now.day)}-$seq';
  }

  /// Records goods returned to a supplier — the mirror image of a GRN.
  ///
  /// For every item the product quantity is reduced and the stock is taken
  /// back out of the FIFO batches (or the single batch the user picked), the
  /// returned value is stored against the supplier and a stock-history line is
  /// written — all atomically. The row then travels to the other PC through
  /// the LAN mirror and the product movement rides the normal stock deltas.
  /// Returns false when no item could be applied (product no longer exists).
  Future<bool> recordSupplierReturn(SupplierReturn record) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    var inserted = false;

    final ok = await db.transaction((txn) async {
      var lineNo = 0;
      for (final item in record.items) {
        lineNo++;
        final productMaps = await txn.query(
          'products',
          where: 'id = ?',
          whereArgs: [item.productId],
        );
        if (productMaps.isEmpty) continue;
        final product = Product.fromMap(productMaps.first);

        // Take the stock back out of the batches. A specific batch wins when
        // the user picked one; otherwise FIFO, just like a sale.
        var remaining = item.quantity;
        final batches = await _fifoBatches(txn, product.id);
        final pickedBatch = item.batchId.isNotEmpty ? item.batchId : null;
        for (final batch in batches) {
          if (remaining <= 0) break;
          if (pickedBatch != null && batch.id != pickedBatch) continue;
          final take = batch.quantity < remaining ? batch.quantity : remaining;
          await txn.update(
            'product_batches',
            {'quantity': batch.quantity - take},
            where: 'id = ?',
            whereArgs: [batch.id],
          );
          remaining -= take;
        }

        await txn.insert('stock_history', {
          'productId': item.productId,
          'productName': item.productName,
          'quantityChanged': -item.quantity,
          'reason': 'Returned to supplier: ${record.reason}',
          'createdAt': now,
        });

        if (record.replacement) {
          // The supplier handed fresh stock back across the counter in the same
          // breath, so the shelf total does not move: the units that left their
          // lot above are answered by a brand-new lot below, and the product's
          // own quantity is deliberately left alone. Because of that,
          // [StockSync] has no product delta to forward — the other PC's
          // on-hand figure is already right — while the fresh lot travels with
          // the rows the mirror already carries (see product_batches).
          await txn.insert('product_batches', {
            'id': const Uuid().v4(),
            'productId': item.productId,
            'batchNumber': _replacementBatchNumber(DateTime.now(), lineNo),
            // An exchange is settled at the price the returned goods were
            // credited at, so the fresh lot carries the same cost.
            'price': item.costPrice,
            'sellingPrice': 0.0,
            'expiryDate': null,
            'quantity': item.quantity,
            'initialQuantity': item.quantity,
            'receivedDate': now,
            'supplierId': record.supplierId,
            'notes': 'Fresh stock supplied in exchange for goods returned',
            'createdAt': now,
            'updatedAt': now,
          });
          await txn.insert('stock_history', {
            'productId': item.productId,
            'productName': item.productName,
            'quantityChanged': item.quantity,
            'reason': 'Replacement received from supplier: ${record.reason}',
            'createdAt': now,
          });
          inserted = true;
          continue;
        }

        var newQty =
            (product.quantity - item.quantity).clamp(0.0, double.infinity);
        // Snap break-bulk stock back onto an exact piece boundary (returns are
        // stored in boxes, but never leave floating-point drift behind).
        if (product.isBreakBulk) {
          newQty =
              (newQty * product.piecesPerBox).round() / product.piecesPerBox;
        }
        await txn.update(
          'products',
          {'quantity': newQty, 'updatedAt': now},
          where: 'id = ?',
          whereArgs: [product.id],
        );

        inserted = true;
      }

      if (inserted) {
        await txn.insert('supplier_returns', record.toMap());
      }
      return inserted;
    });

    if (ok) {
      BackupService.notifyTransaction('supplier return');
    }
    return ok;
  }

  /// Batch number for the fresh lot an exchange hands back.
  ///
  /// Time-stamped to the millisecond: lots are unique per product, so a number
  /// that could repeat would abort the whole return.
  static String _replacementBatchNumber(DateTime at, int lineNo) {
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp = '${at.year}${two(at.month)}${two(at.day)}'
        '${two(at.hour)}${two(at.minute)}${two(at.second)}'
        '${at.millisecond.toString().padLeft(3, '0')}';
    return 'REP-$stamp-$lineNo';
  }

  Future<List<SupplierReturn>> getAllSupplierReturns() async {
    final db = await database;
    final maps = await db.query(
      'supplier_returns',
      orderBy: 'returnDate DESC, createdAt DESC',
    );
    return maps.map(SupplierReturn.fromMap).toList();
  }

  Future<List<SupplierReturn>> getSupplierReturnsBySupplier(
    String supplierId,
  ) async {
    final db = await database;
    final maps = await db.query(
      'supplier_returns',
      where: 'supplierId = ?',
      whereArgs: [supplierId],
      orderBy: 'returnDate DESC, createdAt DESC',
    );
    return maps.map(SupplierReturn.fromMap).toList();
  }

  /// Total value (in shop currency) of supplier returns dated inside a window.
  ///
  /// Excludes exchanges: money the shop did not gain (it received fresh stock
  /// instead) must not be added to the profit figure — see the caller.
  Future<double> getSupplierReturnsTotal(String fromIso, String toIso) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COALESCE(SUM(total), 0) AS t FROM supplier_returns '
      'WHERE returnDate >= ? AND returnDate <= ? '
      'AND COALESCE(replacement, 0) = 0',
      [fromIso, toIso],
    );
    return (rows.first['t'] as num).toDouble();
  }

  // ============== PRODUCT BATCHES ==============
  Future<void> insertProductBatch(ProductBatch batch) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    final map = batch.toMap()..['updatedAt'] = now;
    await db.transaction((txn) async {
      // A lot can only exist once per product (UNIQUE(productId, batchNumber)).
      // Re-entering the same number is an edit of the existing lot, so adjust
      // the product total by the difference instead of adding it twice.
      final existingRows = await txn.query(
        'product_batches',
        where: 'productId = ? AND batchNumber = ?',
        whereArgs: [batch.productId, batch.batchNumber],
      );
      if (existingRows.isNotEmpty) {
        final old = ProductBatch.fromMap(existingRows.first);
        final delta = batch.quantity - old.quantity;
        map['id'] = old.id;
        await txn.update(
          'product_batches',
          map,
          where: 'id = ?',
          whereArgs: [old.id],
        );
        if (delta != 0) {
          await _addToProductTotal(
              txn, batch.productId, delta, 'Batch ${batch.batchNumber} edited');
        }
        return;
      }
      await txn.insert(
        'product_batches',
        map,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      // A received lot is stock that just entered the shop: add it to the
      // product total too, otherwise the batch grows thin while the product's
      // on-hand stays unchanged and the two fall out of step.
      if (batch.quantity > 0) {
        await _addToProductTotal(txn, batch.productId, batch.quantity,
            'Batch ${batch.batchNumber} added');
      }
    });
    BackupService.notifyTransaction('batch');
  }

  Future<List<ProductBatch>> getBatchesByProductId(String productId) async {
    final db = await database;
    final maps = await db.query(
      'product_batches',
      where: 'productId = ?',
      whereArgs: [productId],
      orderBy: 'expiryDate ASC',
    );
    return maps.map(ProductBatch.fromMap).toList();
  }

  Future<List<ProductBatch>> getExpiringBatches(
      {int daysUntilExpiry = 7}) async {
    final db = await database;
    final cutoffDate = DateTime.now().add(Duration(days: daysUntilExpiry));
    final maps = await db.query(
      'product_batches',
      where: 'expiryDate IS NOT NULL AND expiryDate <= ?',
      whereArgs: [cutoffDate.toIso8601String()],
      orderBy: 'expiryDate ASC',
    );
    return maps.map(ProductBatch.fromMap).toList();
  }

  /// Every batch that carries an expiry date, joined with its product name and
  /// ordered soonest-expiry first. Powers the Expiry screen, which is the one
  /// place that shows the whole shop's expiry picture at once (a product
  /// received on several dates simply appears once per batch).
  Future<List<(ProductBatch batch, String productName)>>
      getExpiryOverview() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT pb.*, p.name AS productName
      FROM product_batches pb
      INNER JOIN products p ON p.id = pb.productId
      WHERE pb.expiryDate IS NOT NULL
      ORDER BY pb.expiryDate ASC
    ''');
    final result = <(ProductBatch, String)>[];
    for (final row in rows) {
      result.add((
        ProductBatch.fromMap(row),
        (row['productName'] as String?) ?? '',
      ));
    }
    return result;
  }

  /// `productId -> expiry signals across its stocked batches`, used by the POS
  /// grid so a tile can warn about the item's closest lot instead of the
  /// product-level expiry column, which the Inventory form never sets.
  ///
  /// * `$1` — the soonest expiry still in the future (drives the
  ///   "Exp: X days" badge);
  /// * `$2` — the newest expiry of any stocked lot (if this is already in
  ///   the past, every remaining lot is expired, so the whole item is
  ///   red-flagged as unsellable).
  Future<Map<String, (DateTime?, DateTime?)>> getBatchExpirySignals() async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    final rows = await db.rawQuery('''
      SELECT productId,
             MIN(CASE WHEN expiryDate > ? THEN expiryDate END) AS next,
             MAX(expiryDate) AS latest
      FROM product_batches
      WHERE expiryDate IS NOT NULL AND quantity > 0
      GROUP BY productId
    ''', [now]);
    return {
      for (final row in rows)
        row['productId'] as String: (
          row['next'] == null ? null : DateTime.tryParse(row['next'] as String),
          row['latest'] == null
              ? null
              : DateTime.tryParse(row['latest'] as String),
        ),
    };
  }

  Future<void> updateProductBatch(ProductBatch batch) async {
    final db = await database;
    final now = DateTime.now().toIso8601String();
    final map = batch.toMap()..['updatedAt'] = now;
    await db.transaction((txn) async {
      final oldRows = await txn.query(
        'product_batches',
        where: 'id = ?',
        whereArgs: [batch.id],
      );
      await txn.update(
        'product_batches',
        map,
        where: 'id = ?',
        whereArgs: [batch.id],
      );
      // A quantity edit moves the product total by the difference so batch
      // stock and on-hand stock can never disagree.
      if (oldRows.isNotEmpty) {
        final old = ProductBatch.fromMap(oldRows.first);
        final delta = batch.quantity - old.quantity;
        if (delta != 0) {
          await _addToProductTotal(
              txn, batch.productId, delta, 'Batch ${batch.batchNumber} edited');
        }
      }
    });
    BackupService.notifyTransaction('batch');
  }

  /// Adds [delta] units to a product's on-hand total inside [txn] and logs the
  /// change in stock history (used by batch add/edit so the batch sum always
  /// matches the product total).
  Future<void> _addToProductTotal(
    DatabaseExecutor txn,
    String productId,
    double delta,
    String reason,
  ) async {
    final rows = await txn.query(
      'products',
      where: 'id = ?',
      whereArgs: [productId],
    );
    if (rows.isEmpty) return;
    final product = Product.fromMap(rows.first);
    final newQty = (product.quantity + delta).clamp(0.0, double.infinity);
    await txn.update(
      'products',
      {'quantity': newQty, 'updatedAt': DateTime.now().toIso8601String()},
      where: 'id = ?',
      whereArgs: [product.id],
    );
    await txn.insert('stock_history', {
      'productId': product.id,
      'productName': product.name,
      'quantityChanged': delta,
      'reason': reason,
      'createdAt': DateTime.now().toIso8601String(),
    });
  }

  /// Adds [delta] units to a batch's remaining quantity (used to put stock
  /// back when a sale line is refunded).
  Future<void> addBatchQuantity(String batchId, double delta) async {
    if (batchId.isEmpty || delta == 0) return;
    final db = await database;
    final maps = await db.query(
      'product_batches',
      where: 'id = ?',
      whereArgs: [batchId],
    );
    if (maps.isEmpty) return;
    final batch = ProductBatch.fromMap(maps.first);
    await db.update(
      'product_batches',
      {'quantity': batch.quantity + delta},
      where: 'id = ?',
      whereArgs: [batchId],
    );
    BackupService.notifyTransaction('batch');
  }

  /// Removes a stock batch and subtracts its remaining units from the product
  /// total so stock counts stay consistent. Used to discard a wrong/expired lot.
  Future<void> deleteProductBatch(String batchId) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'product_batches',
        where: 'id = ?',
        whereArgs: [batchId],
      );
      if (rows.isEmpty) return;
      final batch = ProductBatch.fromMap(rows.first);
      await txn.delete(
        'product_batches',
        where: 'id = ?',
        whereArgs: [batchId],
      );

      final productMaps = await txn.query(
        'products',
        where: 'id = ?',
        whereArgs: [batch.productId],
      );
      if (productMaps.isNotEmpty) {
        final product = Product.fromMap(productMaps.first);
        final newQty =
            (product.quantity - batch.quantity).clamp(0.0, double.infinity);
        await txn.update(
          'products',
          {'quantity': newQty, 'updatedAt': DateTime.now().toIso8601String()},
          where: 'id = ?',
          whereArgs: [product.id],
        );
        await txn.insert('stock_history', {
          'productId': product.id,
          'productName': product.name,
          'quantityChanged': -batch.quantity,
          'reason': 'Batch ${batch.batchNumber} deleted',
          'createdAt': DateTime.now().toIso8601String(),
        });
      }
    });
    BackupService.notifyTransaction('batch');
  }

  // ============== REFUND/RETURNS ==============
  Future<void> insertRefundReturn(RefundReturn refund) async {
    final db = await database;
    final refundData = refund.toMap();
    refundData['items'] =
        jsonEncode(refund.items.map((item) => item.toMap()).toList());
    await db.insert(
      'refund_returns',
      refundData,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('refund');
    final itemCount = refund.items.length;
    await logActivity(
      category: 'Refunds',
      action: 'Refund requested',
      entityType: 'refund',
      entityId: refund.id,
      entityName: refund.invoiceNumber.isEmpty
          ? refund.originalSaleId
          : refund.invoiceNumber,
      detail: 'Requested a ${refund.refundMethod} refund of '
          '${refund.totalRefundAmount.toStringAsFixed(2)} across '
          '$itemCount line(s) on bill '
          '${refund.invoiceNumber.isEmpty ? refund.originalSaleId : refund.invoiceNumber}',
      newValue: 'status ${refund.status}',
    );
  }

  Future<List<RefundReturn>> getAllRefunds() async {
    final db = await database;
    final maps = await db.query(
      'refund_returns',
      orderBy: 'requestDate DESC',
    );
    return maps.map((map) {
      final refundData = Map<String, dynamic>.from(map);
      final rawItems = refundData['items'];
      if (rawItems is String) {
        refundData['items'] = jsonDecode(rawItems);
      }
      return RefundReturn.fromMap(refundData);
    }).toList();
  }

  Future<List<RefundReturn>> getPendingRefunds() async {
    final db = await database;
    final maps = await db.query(
      'refund_returns',
      where: 'status = ?',
      whereArgs: ['Pending'],
      orderBy: 'requestDate DESC',
    );
    return maps.map((map) {
      final refundData = Map<String, dynamic>.from(map);
      final rawItems = refundData['items'];
      if (rawItems is String) {
        refundData['items'] = jsonDecode(rawItems);
      }
      return RefundReturn.fromMap(refundData);
    }).toList();
  }

  Future<RefundReturn?> getRefundById(String id) async {
    final db = await database;
    final maps =
        await db.query('refund_returns', where: 'id = ?', whereArgs: [id]);
    if (maps.isNotEmpty) {
      final refundData = Map<String, dynamic>.from(maps.first);
      final rawItems = refundData['items'];
      if (rawItems is String) {
        refundData['items'] = jsonDecode(rawItems);
      }
      return RefundReturn.fromMap(refundData);
    }
    return null;
  }

  Future<void> updateRefundReturn(RefundReturn refund) async {
    final db = await database;
    String beforeStatus = '';
    try {
      final rows = await db.query('refund_returns',
          columns: ['status'],
          where: 'id = ?',
          whereArgs: [refund.id],
          limit: 1);
      if (rows.isNotEmpty) beforeStatus = rows.first['status'] as String? ?? '';
    } catch (_) {}
    final refundData = refund.toMap();
    refundData['items'] =
        jsonEncode(refund.items.map((item) => item.toMap()).toList());
    await db.update(
      'refund_returns',
      refundData,
      where: 'id = ?',
      whereArgs: [refund.id],
    );
    BackupService.notifyTransaction('refund');
    await logActivity(
      category: 'Refunds',
      action: refund.status == beforeStatus
          ? 'Refund edited'
          : 'Refund ${refund.status.toLowerCase()}',
      entityType: 'refund',
      entityId: refund.id,
      entityName: refund.invoiceNumber.isEmpty
          ? refund.originalSaleId
          : refund.invoiceNumber,
      detail: beforeStatus == refund.status
          ? 'Edited refund on bill '
              '${refund.invoiceNumber.isEmpty ? refund.originalSaleId : refund.invoiceNumber}'
          : 'Refund on bill '
              '${refund.invoiceNumber.isEmpty ? refund.originalSaleId : refund.invoiceNumber} '
              'marked ${refund.status}',
      oldValue: beforeStatus,
      newValue: refund.status,
    );
  }

  Future<List<RefundReturn>> getRefundsBySale(String saleId) async {
    final db = await database;
    final maps = await db.query(
      'refund_returns',
      where: 'originalSaleId = ?',
      whereArgs: [saleId],
      orderBy: 'requestDate DESC',
    );
    return maps.map((map) {
      final refundData = Map<String, dynamic>.from(map);
      final rawItems = refundData['items'];
      if (rawItems is String) {
        refundData['items'] = jsonDecode(rawItems);
      }
      return RefundReturn.fromMap(refundData);
    }).toList();
  }

  Future<List<RefundReturn>> getRefundsByDateRange(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final (fromIso, toIso) = isoBounds(start, end);
    final maps = await db.query('refund_returns');
    final results = <RefundReturn>[];

    bool inRange(String? stamp) =>
        stamp != null &&
        stamp.isNotEmpty &&
        stamp.compareTo(fromIso) >= 0 &&
        stamp.compareTo(toIso) <= 0;

    for (final map in maps) {
      final refundData = Map<String, dynamic>.from(map);
      final rawItems = refundData['items'];
      if (rawItems is String) {
        refundData['items'] = jsonDecode(rawItems);
      }
      final status = (refundData['status'] as String? ?? '').toLowerCase();
      if (status == 'processed') {
        final stamp =
            (refundData['processedDate'] as String?)?.isNotEmpty == true
                ? (refundData['processedDate'] as String?)
                : (refundData['createdAt'] as String?);
        if (inRange(stamp)) {
          results.add(RefundReturn.fromMap(refundData));
        }
        continue;
      }
      if (inRange(refundData['createdAt'] as String?) ||
          inRange(refundData['requestDate'] as String?)) {
        results.add(RefundReturn.fromMap(refundData));
      }
    }
    results.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return results;
  }

  /// Headline stock figures for the cashier balance report: how many products
  /// are listed, the units on hand and what that stock is worth at the price
  /// the shop paid for it.
  Future<Map<String, double>> getStockSummary() async {
    final db = await database;
    final row = (await db.rawQuery(
      'SELECT COUNT(*) AS n, '
      'COALESCE(SUM(quantity),0) AS units, '
      'COALESCE(SUM(quantity * buyingPrice),0) AS value '
      'FROM products',
    ))
        .first;
    return {
      'count': (row['n'] as num?)?.toDouble() ?? 0,
      'units': (row['units'] as num?)?.toDouble() ?? 0,
      'value': (row['value'] as num?)?.toDouble() ?? 0,
    };
  }

  // ============== PURCHASE ORDERS ==============
  Future<void> insertPurchaseOrder(PurchaseOrder order) async {
    final db = await database;
    final data = order.toMap();
    data['items'] = jsonEncode(order.items.map((e) => e.toMap()).toList());
    await db.insert(
      'purchase_orders',
      data,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    BackupService.notifyTransaction('purchase order');
  }

  Future<List<PurchaseOrder>> getAllPurchaseOrders() async {
    final db = await database;
    final maps = await db.query('purchase_orders', orderBy: 'orderDate DESC');
    return maps.map(_decodePurchaseOrder).toList();
  }

  Future<PurchaseOrder?> getPurchaseOrderById(String id) async {
    final db = await database;
    final maps =
        await db.query('purchase_orders', where: 'id = ?', whereArgs: [id]);
    if (maps.isEmpty) {
      return null;
    }
    return _decodePurchaseOrder(maps.first);
  }

  Future<List<PurchaseOrder>> getPendingPurchaseOrders() async {
    final db = await database;
    final maps = await db.query(
      'purchase_orders',
      where: 'status = ?',
      whereArgs: ['Ordered'],
      orderBy: 'orderDate DESC',
    );
    return maps.map(_decodePurchaseOrder).toList();
  }

  /// Mark a purchase order as received: increase product stock, upsert a
  /// product batch for the delivery, and log stock history. All in one
  /// transaction so a partial failure cannot corrupt stock levels.
  Future<void> receivePurchaseOrder(PurchaseOrder order) async {
    if (order.isReceived || order.isCancelled) {
      return;
    }
    final db = await database;
    await db.transaction((txn) async {
      final now = DateTime.now().toIso8601String();
      for (final item in order.items) {
        final productMaps = await txn.query(
          'products',
          where: 'id = ?',
          whereArgs: [item.productId],
        );
        if (productMaps.isEmpty) {
          continue;
        }
        final product = Product.fromMap(productMaps.first);
        await txn.update(
          'products',
          {
            'quantity': product.quantity + item.quantity,
            // Keep the product's cost in step with the latest delivery so
            // profit fallbacks stay accurate (selling price is unchanged; the
            // new batch records its own selling price for FIFO).
            if (item.costPrice > 0) 'buyingPrice': item.costPrice,
            'updatedAt': now,
          },
          where: 'id = ?',
          whereArgs: [item.productId],
        );

        await txn.insert('stock_history', {
          'productId': item.productId,
          'productName': item.productName,
          'quantityChanged': item.quantity,
          'reason': 'Purchase order ${order.orderNumber} received',
          'createdAt': now,
        });

        final existing = await txn.query(
          'product_batches',
          where: 'productId = ? AND batchNumber = ?',
          whereArgs: [item.productId, order.orderNumber],
        );
        if (existing.isNotEmpty) {
          final batch = ProductBatch.fromMap(existing.first);
          await txn.update(
            'product_batches',
            {
              'quantity': batch.quantity + item.quantity,
              'initialQuantity': batch.initialQuantity + item.quantity,
              'updatedAt': now,
            },
            where: 'id = ?',
            whereArgs: [batch.id],
          );
        } else {
          await txn.insert('product_batches', {
            'id': const Uuid().v4(),
            'productId': item.productId,
            'batchNumber': order.orderNumber,
            'price': item.costPrice,
            'sellingPrice': product.sellingPrice,
            'expiryDate': null,
            'quantity': item.quantity,
            'initialQuantity': item.quantity,
            'receivedDate': DateTime.now().toIso8601String(),
            'supplierId': order.supplierId,
            'notes': 'Received via ${order.orderNumber}',
            'createdAt': now,
            'updatedAt': now,
          });
        }
      }

      await txn.update(
        'purchase_orders',
        {'status': 'Received', 'receivedDate': now},
        where: 'id = ?',
        whereArgs: [order.id],
      );
    });
    BackupService.notifyTransaction('goods received');
  }

  Future<void> cancelPurchaseOrder(String id) async {
    final db = await database;
    await db.update(
      'purchase_orders',
      {'status': 'Cancelled'},
      where: 'id = ?',
      whereArgs: [id],
    );
    BackupService.notifyTransaction('purchase order');
  }

  PurchaseOrder _decodePurchaseOrder(Map<String, dynamic> map) {
    final data = Map<String, dynamic>.from(map);
    final rawItems = data['items'];
    if (rawItems is String) {
      data['items'] = jsonDecode(rawItems);
    }
    return PurchaseOrder.fromMap(data);
  }
}

/// One table carried by the LAN data mirror.
///
/// [dateExpr] drives both the change fingerprint and the incremental pull — it
/// may be a plain column or a `COALESCE(...)` when a row's "last touched"
/// moment is not its creation date (a refund is finished on [processedDate]).
/// [sumColumn] lets an *edit* to an existing row (a corrected expense, a refund
/// that just got processed) move the fingerprint even when the row's own date
/// did not change. [parentTable]/[parentColumn] mark a child table with no date
/// of its own that therefore travels with its parent.
class _MirrorTable {
  const _MirrorTable(
    this.table,
    this.dateExpr, {
    this.sumColumn,
    this.parentTable,
    this.parentColumn,
    this.pushOnly = false,
  });

  final String table;
  final String dateExpr;
  final String? sumColumn;
  final String? parentTable;
  final String? parentColumn;

  /// Contributed upward by a terminal but never shipped back down: the server's
  /// authoritative copy already reaches every client through the catalog pull
  /// (see catalogRevision/upsertCatalog), so sending it down the mirror too
  /// would only duplicate traffic — and would make a not-yet-updated client
  /// choke on a table it does not know.
  final bool pushOnly;
}

/// The tables the mirror ships, in insert order (parents before children).
const List<_MirrorTable> _mirrorTables = [
  // Categories and products travel BOTH ways, so a new item — or a whole new
  // category — typed in on the office laptop while the counter is busy reaches
  // the POS machine, and one created at the counter reaches the laptop. They
  // lead the list because everything below references them (products reference
  // categories; batches, GRN lines and bills reference products).
  //
  // They are `pushOnly`: the office PC pushes them UP to the server, and every
  // client still receives them the usual way through the catalog pull, so the
  // mirror never ships them back down (no duplicate traffic, and an older
  // client that has not been updated never sees a table it does not know).
  //
  // They are clocked by `createdAt`, never `updatedAt`, on purpose: every sale
  // bumps its products' updatedAt, so an updatedAt clock would re-ship those
  // rows on every heartbeat and make the other PC repaint non-stop for nothing.
  // Only a *new* item (or category) needs to travel up; edits stay the server's
  // job, whose catalog is authoritative and is what every terminal pulls down.
  //
  // Stock quantities are the one thing this must never clobber. The merge in
  // [applyMirror] keeps the LOCAL quantity whenever the product already exists
  // here, so a client's on-hand figure can never overwrite a bill the server
  // rang up in the same second. Only a genuinely new product lands with the
  // quantity it was created with, and every later movement travels separately
  // as a delta (see [StockSync] and [applyStockDeltas]).
  _MirrorTable('categories', 'createdAt', pushOnly: true),
  _MirrorTable('products', 'createdAt', pushOnly: true),
  // A removed item has to keep saying so on the other PC, so the deletion
  // travels as a row of its own (see [deleteProduct] and [applyMirror]). It is
  // NOT push-only — unlike products/categories, there is no catalog pull to
  // carry it, so it must move both ways: up from the machine that deleted, and
  // down from the server to every other terminal. Clocked by `deletedAt`.
  //
  // It sits *after* products deliberately: should a tombstone and a product row
  // for the same id ever arrive together, the replay below wins.
  _MirrorTable('mirror_deletions', 'deletedAt'),
  _MirrorTable('sales', 'saleDate', sumColumn: 'totalAmount'),
  // Ledger rows carry a *business* date the user can back-date (a wastage
  // dated last week), so the sync clock is the later of that business date and
  // the row's own createdAt. Otherwise a row dated at midnight — what the date
  // picker returns for "today" — sorts before the push watermark and would
  // never travel to the other PC.
  _MirrorTable('expenses', 'MAX(expenseDate, createdAt)', sumColumn: 'amount'),
  _MirrorTable(
      'wastages',
      'MAX(COALESCE(updatedAt, \'\'), '
          'COALESCE(wastageDate, \'\'), COALESCE(createdAt, \'\'))',
      sumColumn: 'lossValue'),
  // A bought reload can be corrected in place on the admin PC (amount, cost,
  // supplier, note), so the clock has to be the latest of creation, sale AND
  // last edit — otherwise the edit never qualifies for the incremental pull
  // and the other terminal shows the old figure for ever. `sumColumn` catches
  // the money changing even if a row somehow arrives without a stamp.
  _MirrorTable(
    'reload_cards',
    "MAX(COALESCE(NULLIF(usedAt, ''), createdAt), "
        "COALESCE(NULLIF(updatedAt, ''), createdAt))",
    sumColumn: 'value',
  ),
  _MirrorTable(
    'refund_returns',
    'MAX(COALESCE(processedDate, createdAt), createdAt)',
    sumColumn: 'totalRefundAmount',
  ),
  _MirrorTable('productions', 'producedAt'),
  _MirrorTable(
    'production_components',
    '',
    parentTable: 'productions',
    parentColumn: 'productionId',
  ),
  _MirrorTable('recipes', 'updatedAt'),
  _MirrorTable(
    'recipe_items',
    '',
    parentTable: 'recipes',
    parentColumn: 'recipeId',
  ),
  _MirrorTable('goods_received_notes', 'MAX(receivedDate, createdAt)',
      sumColumn: 'total'),
  _MirrorTable(
    'purchase_orders',
    'MAX(COALESCE(receivedDate, orderDate), createdAt)',
    sumColumn: 'total',
  ),
  _MirrorTable('supplier_payments', 'MAX(paymentDate, createdAt)',
      sumColumn: 'amount'),
  // Goods returned to a supplier ride the mirror so the other PC learns about
  // the credit and its value in one heartbeat — exactly like a payment or GRN.
  // The stock that went back out of the shelves travels separately as a delta
  // (see applyStockDeltas), like every other stock movement.
  _MirrorTable(
    'supplier_returns',
    'MAX(COALESCE(returnDate, createdAt), createdAt)',
    sumColumn: 'total',
  ),
  // Customers and suppliers ride the same mirror so a new contact typed on the
  // cashier PC reaches the admin PC (and back) within one heartbeat, instead of
  // only travelling server -> client through the catalog.
  _MirrorTable('customers', 'MAX(updatedAt, createdAt)'),
  _MirrorTable('suppliers', 'MAX(updatedAt, createdAt)'),
  // Batch lots travel both ways so an expiry date entered on either PC (GRN
  // on the counter, receiving on the office machine) reaches the other PC and
  // the Expiry screen is complete everywhere. The clock is the latest of the
  // row's creation, received date and last edit (`updatedAt` is bumped by any
  // in-place change, so a corrected expiry date travels too). Stock quantities
  // are NOT taken from here — see the merge in [applyMirror], which never
  // clobbers a local quantity.
  _MirrorTable(
    'product_batches',
    'COALESCE(updatedAt, receivedDate, createdAt)',
  ),
  // Shopping bags: the tier rows (including their own stock — bag stock moves
  // rarely and from one counter, so each movement ships the updated row) and
  // the sold / shop-use / restock usage log that drives the dashboard numbers.
  _MirrorTable('shopping_bags', 'COALESCE(updatedAt, createdAt)'),
  _MirrorTable('shopping_bag_usage', 'createdAt', sumColumn: 'value'),
  // The audit trail travels both ways: "who changed what, and when" has to read
  // the SAME on every machine. It was previously written only to the local
  // database and never mirrored, so each PC's Activity Log showed just its own
  // actions — the other terminal's sales, GRNs and reload edits were missing,
  // which is exactly the "activity log is not syncing" fault.
  //
  // Rows are append-only and carry a stable uuid `id` and an immutable
  // `createdAt`, so the clock is `createdAt` and an incoming row can never
  // rewrite or re-order one already recorded here. It is NOT push-only: unlike
  // products/categories there is no catalog pull to carry it, so it must move up
  // from the machine that made the change AND down to the others.
  _MirrorTable('activity_log', 'createdAt'),
];

/// Tables a mirrored deletion tombstone is allowed to empty.
///
/// Deliberately a fixed whitelist rather than "whatever the row says": the
/// tombstone arrives over the LAN from another machine, and a row must never be
/// able to name an arbitrary table (or drop the ledger). These are the two the
/// UI can actually delete.
const Map<String, String> _deletableTables = {
  'products': 'products',
  'categories': 'categories',
  // The Reload screen's admin-only Delete records a tombstone too, so removing
  // a reload entry here removes it on the other PC. Bounded to the ledgers the
  // UI can genuinely delete from — nothing else may be named.
  'reload_cards': 'reload_cards',
  // Deleting a wrongly-keyed expense has to stick on the other PC as well, or
  // the drawer total the cashier reconciles against would disagree between the
  // two machines.
  'expenses': 'expenses',
};

/// Look up a mirror descriptor by table name (used to reach a child table's
/// parent clock).
_MirrorTable? _mirrorSpec(String table) {
  for (final spec in _mirrorTables) {
    if (spec.table == table) return spec;
  }
  return null;
}

/// The sync clock of one reload row — the latest of when it was keyed, sold or
/// corrected — as a plain string, so two copies of the same record can be
/// compared and the newer edit kept.
String _reloadStamp(Map<String, Object?> row) {
  var latest = '';
  for (final key in const ['createdAt', 'usedAt', 'updatedAt']) {
    final value = row[key];
    if (value is String && value.isNotEmpty && value.compareTo(latest) > 0) {
      latest = value;
    }
  }
  return latest;
}
