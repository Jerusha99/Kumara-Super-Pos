import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../core/utils/secure_storage.dart';
import '../../core/utils/startup_log.dart';
import '../database/database_service.dart';
import '../models/shop_settings.dart';

class BackupRunResult {
  const BackupRunResult({
    required this.localSaved,
    required this.githubUploaded,
    required this.driveConfigured,
    required this.driveUploaded,
    this.localPath,
    this.message,
  });

  /// The durable encrypted local copy (or at least the crash-safe temp copy)
  /// was written.
  final bool localSaved;

  /// The copy reached GitHub, either by git push or the REST API.
  final bool githubUploaded;

  /// Google Drive backup is switched on, so the Drive result is meaningful.
  final bool driveConfigured;

  /// The copy reached Google Drive.
  final bool driveUploaded;

  final String? localPath;
  final String? message;

  bool get isSuccess => localSaved;

  // Back-compat aliases for callers that only ever knew about the Drive cloud.
  bool get cloudEnabled => driveConfigured;
  bool get cloudUploaded => driveUploaded;

  /// One plain-language line naming every destination, for snackbars.
  String get summary {
    if (!localSaved) return message ?? 'Backup failed.';
    final parts = <String>['Local saved'];
    parts.add(githubUploaded ? 'GitHub uploaded' : 'GitHub failed');
    return parts.join('  Â·  ');
  }
}

/// Live view of the automatic backup pipeline, used by the Settings screen to
/// show the shop owner exactly what has been saved and pushed, in plain words.
@immutable
class BackupCloudStatus {
  const BackupCloudStatus({
    this.lastTransactionAt,
    this.lastTransaction = '',
    this.lastLocalSnapshotAt,
    this.localSnapshotFolder = '',
    this.localSnapshotCount = 0,
    this.lastDrivePushAt,
    this.lastDriveError,
    this.lastGithubPushAt,
    this.lastGithubError,
    this.working = false,
  });

  final DateTime? lastTransactionAt;
  final String lastTransaction;
  final DateTime? lastLocalSnapshotAt;
  final String localSnapshotFolder;
  final int localSnapshotCount;
  final DateTime? lastDrivePushAt;
  final String? lastDriveError;
  final DateTime? lastGithubPushAt;
  final String? lastGithubError;
  final bool working;

  bool get driveHealthy => lastDrivePushAt != null && lastDriveError == null;
  bool get githubHealthy => lastGithubPushAt != null && lastGithubError == null;

  BackupCloudStatus copyWith({
    DateTime? lastTransactionAt,
    String? lastTransaction,
    DateTime? lastLocalSnapshotAt,
    String? localSnapshotFolder,
    int? localSnapshotCount,
    DateTime? lastDrivePushAt,
    String? lastDriveError,
    bool clearDriveError = false,
    DateTime? lastGithubPushAt,
    String? lastGithubError,
    bool clearGithubError = false,
    bool? working,
  }) {
    return BackupCloudStatus(
      lastTransactionAt: lastTransactionAt ?? this.lastTransactionAt,
      lastTransaction: lastTransaction ?? this.lastTransaction,
      lastLocalSnapshotAt: lastLocalSnapshotAt ?? this.lastLocalSnapshotAt,
      localSnapshotFolder: localSnapshotFolder ?? this.localSnapshotFolder,
      localSnapshotCount: localSnapshotCount ?? this.localSnapshotCount,
      lastDrivePushAt: lastDrivePushAt ?? this.lastDrivePushAt,
      lastDriveError:
          clearDriveError ? null : (lastDriveError ?? this.lastDriveError),
      lastGithubPushAt: lastGithubPushAt ?? this.lastGithubPushAt,
      lastGithubError: clearGithubError
          ? null
          : (lastGithubError ?? this.lastGithubError),
      working: working ?? this.working,
    );
  }
}

/// Backups for RandilPOS.
///
/// Every transaction (a bill, a goods received note, a wastage entry, a
/// refund, an expense, a supplier payment, a product edit, ...) calls
/// [notifyTransaction]. That immediately writes a crash-safe copy of the
/// database into the machine's temporary folder, and then pushes the very same
/// database file to Google Drive and GitHub in the background.
class BackupService {
  factory BackupService() => _instance;

  BackupService._internal();
  static final BackupService _instance = BackupService._internal();

  static const String preferredWindowsBackupPath =
      r'C:\Program Files\POS\backups';

  static const String googleDriveApiUrl =
      'https://www.googleapis.com/drive/v3/files';
  static const String multipartUploadUrl =
      'https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart';
  static const String mediaUpdateUrl =
      'https://www.googleapis.com/upload/drive/v3/files';

  // Google API OAuth client used for the shop's Drive backups. These are fixed
  // in the app on purpose: the Drive upload must keep working for years and must
  // not be breakable (or turn-off-able) from the admin Settings screen.
  // Redacted in this public copy. Provide your own OAuth client credentials
  // in a private build or via secure configuration.
  static const String clientId = '<YOUR_GOOGLE_OAUTH_CLIENT_ID>';
  static const String clientSecret = '<YOUR_GOOGLE_OAUTH_CLIENT_SECRET>';

  /// The shop's long-lived Drive refresh token. When filled in here, Drive
  /// backup needs no setup at all on any PC. While empty, the app falls back to
  /// the one-time Refresh Token field in Settings.
  static const String driveRefreshToken = '';

  /// True when the complete durable Drive credential set is built into the app.
  static bool get builtInDriveConfigured =>
      clientId.isNotEmpty &&
      clientSecret.isNotEmpty &&
      driveRefreshToken.isNotEmpty;

  // Shared Google Drive folder that the shop backups are uploaded into.
  static const String defaultGoogleDriveFolderId =
      '1N0YvowmSVGnI-X6MWfQf3o6ux880JHom';

  /// Fixed file names. Re-using one name in the cloud means each push
  /// overwrites the previous copy instead of filling the folder with hundreds
  /// of files - which is what makes the cloud backup quick and tidy.
  static const String driveFileName = 'RandilPOS_database.db';
  static const String githubFileName = 'RandilPOS_database.db';
  static const String githubFolder = 'database-backups';

  // Backup configuration
  static const int backupIntervalDays = 1;
  /// How long history is kept everywhere: ~2 years of daily backups.
  static const int autoDeleteDays = 730;
  /// Recent 15-minute crash-safe temp copies kept in the temp folder (~1 day).
  static const int snapshotsToKeep = 96;
  /// Dated history copies (one per day) kept in local + Drive + GitHub (~2
  /// years).
  static const int dailyBackupsToKeep = 730;

  /// Minimum time between two cloud pushes. A local copy is written for every
  /// single transaction; the cloud copy follows within this window so a busy
  /// till never waits for the internet.
  static const Duration cloudPushInterval = Duration(seconds: 45);

  // ===================== live status (shared, static) =====================
  static final ValueNotifier<BackupCloudStatus> status =
      ValueNotifier<BackupCloudStatus>(const BackupCloudStatus());

  static void _publishStatus(BackupCloudStatus Function(BackupCloudStatus) f) {
    try {
      status.value = f(status.value);
    } catch (_) {}
  }

  String? _lastError;

  String? get lastError => _lastError;

  String _lastCloudStatus = '';
  String get lastCloudStatus => _lastCloudStatus;

  // ===================== every-transaction pipeline ========================
  static bool _snapshotRunning = false;
  static bool _snapshotQueued = false;
  static bool _cloudRunning = false;
  static bool _cloudQueued = false;
  static Timer? _snapshotDebounce;
  static DateTime? _snapshotFirstPendingAt;

  /// How long the crash-safe copy waits for a burst of writes to finish.
  ///
  /// One bill touches several tables (sale, stock history, activity log, reload
  /// value), and the old pipeline wrote a whole-database snapshot for *each* of
  /// those writes. Waiting for a short quiet moment means one copy per bill
  /// instead of three or four, while the copy is still taken immediately after
  /// the sale is committed.
  static const Duration _snapshotQuietPeriod = Duration(milliseconds: 1200);

  /// The longest a committed transaction may wait for its copy while the till
  /// keeps writing without a quiet moment (a busy counter at lunchtime).
  static const Duration _snapshotMaxDelay = Duration(seconds: 10);

  /// Test-only: when false, [notifyTransaction] does nothing, so unit tests do
  /// not write snapshots into the real data folder or start cloud-push timers.
  static bool transactionNotificationsEnabled = true;

  /// Called by every write path in the app. Never throws, never blocks the UI.
  static void notifyTransaction(String kind) {
    if (!transactionNotificationsEnabled) return;
    final now = DateTime.now();
    _publishStatus((s) => s.copyWith(
          lastTransactionAt: now,
          lastTransaction: kind,
          working: true,
        ));
    // Local crash-safe copy shortly after this burst of writes. Cloud copies
    // (GitHub + Drive) are uploaded once a day at 6 PM (see
    // [_scheduleDailyCloudBackup]) so the repo cannot bloat and two PCs cannot
    // race on the same files.
    _scheduleLocalSnapshot();
  }

  /// Coalesces a burst of writes into one snapshot: wait for [_snapshotQuietPeriod]
  /// of quiet, but never longer than [_snapshotMaxDelay] from the first write.
  static void _scheduleLocalSnapshot() {
    final now = DateTime.now();
    _snapshotFirstPendingAt ??= now;
    var delay = _snapshotQuietPeriod;
    final waited = now.difference(_snapshotFirstPendingAt!);
    if (waited + delay > _snapshotMaxDelay) {
      delay = _snapshotMaxDelay - waited;
      if (delay.isNegative) delay = Duration.zero;
    }
    _snapshotDebounce?.cancel();
    _snapshotDebounce = Timer(delay, () {
      _snapshotDebounce = null;
      _snapshotFirstPendingAt = null;
      unawaited(_runLocalSnapshotPass());
    });
  }

  static Future<void> _runLocalSnapshotPass() async {
    if (_snapshotRunning) {
      _snapshotQueued = true;
      return;
    }
    _snapshotRunning = true;
    try {
      do {
        _snapshotQueued = false;
        await _instance._writeLocalSnapshot();
      } while (_snapshotQueued);
    } finally {
      _snapshotRunning = false;
      _publishStatus((s) => s.copyWith(working: false));
    }
  }

  /// One cloud pass: refreshes the fixed copy on GitHub + Google Drive. Kept for
  /// the manual path; the automatic schedule runs once a day at 6 PM.
  static Future<void> _runCloudPass({bool archive = false}) async {
    if (_cloudRunning) {
      _cloudQueued = true;
      return;
    }
    _cloudRunning = true;
    try {
      do {
        _cloudQueued = false;
        await _instance._pushSnapshotToCloud(archive: archive);
      } while (_cloudQueued);
    } finally {
      _cloudRunning = false;
    }
  }

  /// Crash-safe copy of the live database into the machine's temp folder.
  /// Returns the newest snapshot path, or null when it could not be written.
  Future<String?> snapshotToTempFolder({String prefix = 'pos'}) async {
    final dir = await tempSnapshotDirectory();
    final stamp = _fileStamp(DateTime.now());
    final name = '${prefix}_$stamp.db';
    return _writeSnapshotInto(dir.path, name);
  }

  /// Same as [snapshotToTempFolder] but prunes the rotating copies and updates
  /// the live backup status shown in Settings.
  Future<String?> _writeLocalSnapshot() async {
    final dir = await tempSnapshotDirectory();
    final stamp = _fileStamp(DateTime.now());
    final written =
        await _writeSnapshotInto(dir.path, 'pos_$stamp.db');
    if (written == null) {
      return null;
    }
    // One directory listing covers both pruning and the file count. The latest
    // copy is [_lastLocalSnapshot]; cloud pushes read it directly, so a second
    // full-database `latest.db` copy per transaction is no longer written.
    final count = await _pruneAndCountSnapshots(dir);
    _lastLocalSnapshot = written;
    _publishStatus((s) => s.copyWith(
          lastLocalSnapshotAt: DateTime.now(),
          localSnapshotFolder: dir.path,
          localSnapshotCount: count,
        ));
    return written;
  }

  static String? _lastLocalSnapshot;

  /// Newest temp-folder snapshot path, if any.
  String? get lastLocalSnapshot => _lastLocalSnapshot;

  /// SQLite factory with its OWN background isolate, used only for the
  /// whole-database copies.
  ///
  /// `databaseFactoryFfi` sends every call â€” even from a separate Database
  /// instance â€” through ONE shared isolate. Opening a "second connection" from
  /// it did not help: a full `VACUUM INTO` still ran in front of the login and
  /// dashboard queries, so on a cold shop PC the launch copy held the till for
  /// seconds and looked like a freeze. `createDatabaseFactoryFfi()` spawns a
  /// genuinely separate isolate, so the copy now runs beside the screens.
  /// sqlite3 is loaded process-wide by `sqfliteFfiInit()` in main, so this
  /// factory needs no extra init callback.
  static DatabaseFactory? _snapshotDatabaseFactory;

  static DatabaseFactory get snapshotDatabaseFactory =>
      _snapshotDatabaseFactory ??= createDatabaseFactoryFfi();

  /// Test seam for the backup isolate factory (identifies parallel copying).
  @visibleForTesting
  static DatabaseFactory get debugSnapshotFactory => snapshotDatabaseFactory;

  /// Writes a consistent copy of [livePath] to [targetPath] on the backup
  /// isolate, never on the isolate the till uses.
  Future<bool> _vacuumIntoDedicated(String livePath, String targetPath) =>
      _vacuumIntoWith(snapshotDatabaseFactory, livePath, targetPath,
          readOnly: true);

  /// Same copy, optionally with a writable connection for SQLite builds that
  /// refuse `VACUUM INTO` from a read-only one. Still fully off the till's
  /// isolate, so a retry cannot stall the shop either.
  Future<bool> _vacuumIntoWith(
    DatabaseFactory factory,
    String livePath,
    String targetPath, {
    bool readOnly = true,
  }) async {
    Database? side;
    try {
      side = await factory.openDatabase(
        livePath,
        options: OpenDatabaseOptions(
          readOnly: readOnly,
          singleInstance: false,
          onConfigure: (db) async {
            try {
              await db.execute('PRAGMA busy_timeout=8000');
            } catch (_) {}
          },
        ),
      );
      final escaped = targetPath.replaceAll("'", "''");
      await side.execute("VACUUM INTO '$escaped'");
      return await File(targetPath).exists();
    } catch (e) {
      developer.log('detached snapshot failed: $e', name: 'BackupService');
      return false;
    } finally {
      try {
        await side?.close();
      } catch (_) {}
    }
  }

  /// Test seam for [_vacuumIntoDedicated].
  @visibleForTesting
  Future<bool> debugVacuumInto(String livePath, String targetPath) =>
      _vacuumIntoDedicated(livePath, targetPath);

  /// Writes a consistent copy of the live database. `VACUUM INTO` is used
  /// first because it produces a complete, consistent file even while the till
  /// is writing; a plain file copy (after flushing any pending journal) is the
  /// fallback. The file only appears under its final name once it is whole, so
  /// a power cut can never leave a half-written backup behind.
  Future<String?> _writeSnapshotInto(String dirPath, String fileName) async {
    _lastError = null;
    try {
      final livePath = await DatabaseService().getDatabasePath();
      final liveFile = File(livePath);
      if (!await liveFile.exists()) {
        _lastError = 'Database file not found at $livePath';
        return null;
      }

      var target = p.join(dirPath, fileName);
      // Never overwrite an existing snapshot (VACUUM INTO refuses to).
      var attempt = 1;
      while (await File(target).exists() && attempt < 50) {
        final base = fileName.replaceAll(RegExp(r'\.db$'), '');
        target = p.join(dirPath, '${base}_$attempt.db');
        attempt++;
      }

      final tmp = '$target.writing';
      if (await File(tmp).exists()) {
        await File(tmp).delete();
      }

      // Copy on the backup isolate: a launch snapshot must never queue in
      // front of the login query, whatever the disk speed.
      var created = await _vacuumIntoDedicated(livePath, tmp);
      if (!created) {
        // A few SQLite builds refuse VACUUM INTO from a read-only connection.
        // Retry writable â€” still on the backup isolate, not the till's.
        created = await _vacuumIntoWith(
          snapshotDatabaseFactory,
          livePath,
          tmp,
          readOnly: false,
        );
      }
      if (!created) {
        // Last resort for an older SQLite build: the shared connection. This
        // one can briefly block the screens, so it is only reached when both
        // isolated attempts have failed.
        try {
          final db = await DatabaseService().database;
          final escaped = tmp.replaceAll("'", "''");
          await db.execute("VACUUM INTO '$escaped'");
          created = await File(tmp).exists();
        } catch (_) {
          created = false;
        }
      }

      if (!created) {
        // Fallback: flush any pending writes, then copy the file.
        try {
          final db = await DatabaseService().database;
          await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
        } catch (_) {}
        try {
          await liveFile.copy(tmp);
          created = await File(tmp).exists();
        } catch (_) {
          created = false;
        }
      }

      if (!created) {
        _lastError = 'Backup file could not be created in $dirPath';
        return null;
      }

      if (await File(target).exists()) {
        await File(target).delete();
      }
      await File(tmp).rename(target);
      return target;
    } catch (e) {
      _lastError = e.toString();
      developer.log('snapshot failed: $e', name: 'BackupService');
      return null;
    }
  }

  /// The temporary folder every transaction is copied into.
  Future<Directory> tempSnapshotDirectory() async {
    Directory? base;
    try {
      base = await getTemporaryDirectory();
    } catch (_) {}
    if (base == null || !_writable(base.path)) {
      base = DatabaseService().snapshotsDirectory();
    }
    final dir = Directory(p.join(base.path, 'RandilPOS_Backups'));
    try {
      if (!await dir.exists()) await dir.create(recursive: true);
    } catch (_) {
      return DatabaseService().snapshotsDirectory();
    }
    _publishStatus((s) => s.copyWith(localSnapshotFolder: dir.path));
    return dir;
  }

  static bool _writable(String path) {
    try {
      final probe = File(p.join(path, '.randil_write_probe'));
      probe.writeAsStringSync('ok');
      if (probe.existsSync()) probe.deleteSync();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Deletes the oldest rotating snapshots and dated history copies beyond the
  /// configured limits, and returns how many rotating snapshots remain.
  ///
  /// Uses asynchronous file APIs. The previous version called `listSync` and a
  /// `statSync` per file on the UI isolate after *every* write, which made the
  /// till jank once the folder held hundreds of copies. Snapshot names are
  /// timestamp-prefixed (`pos_YYYYMMDD_HHMMSS.db`), so sorting by name is also
  /// sorting by time and no `stat` call is needed at all.
  static Future<int> _pruneAndCountSnapshots(Directory dir) async {
    final rotating = <File>[];
    final daily = <File>[];
    try {
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.endsWith('.db')) continue;
        if (name.startsWith('pos_')) {
          rotating.add(entity);
        } else if (name.startsWith('daily_')) {
          daily.add(entity);
        }
      }
    } catch (_) {
      return 0;
    }
    int newestFirst(File a, File b) =>
        p.basename(b.path).compareTo(p.basename(a.path));
    rotating.sort(newestFirst);
    daily.sort(newestFirst);
    for (final old in rotating.skip(snapshotsToKeep)) {
      try {
        await old.delete();
      } catch (_) {}
    }
    // Dated history copies kept ~2 years (written once a day by the heavy pass).
    for (final old in daily.skip(dailyBackupsToKeep)) {
      try {
        await old.delete();
      } catch (_) {}
    }
    return rotating.length > snapshotsToKeep
        ? snapshotsToKeep
        : rotating.length;
  }

  /// Sync prune used by the daily/manual backup folders (not the per-write
  /// snapshot loop, which uses [_pruneAndCountSnapshots]).
  static void _prune(Directory dir, {required int keep, required String prefix}) {
    try {
      final files = (dir
              .listSync()
              .whereType<File>()
              .where((f) =>
                  f.path.endsWith('.db') &&
                  p.basename(f.path).startsWith(prefix))
              .toList())
        ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
      for (final old in files.skip(keep)) {
        try {
          old.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  static String _fileStamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}'
        '${two(t.minute)}${two(t.second)}';
  }

  /// `YYYYMMDD`, used for the once-a-day history copy name.
  static String _dayStamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}';
  }

  static const String _prefsLastDailyArchive = 'last_daily_archive_date';

  /// True once per calendar day, so the dated history copy (local + GitHub +
  /// Drive) is written only once a day. Writing it every hour would grow the
  /// Drive folder and â€” worse â€” the git history without bound (git keeps every
  /// version forever: ~0.6 MB/hour is ~10 GB over two years), which is exactly
  /// what silently breaks a "keep it for years" backup.
  Future<bool> _claimDailyArchive() async {
    final today = _dayStamp(DateTime.now());
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_prefsLastDailyArchive) == today) return false;
      await prefs.setString(_prefsLastDailyArchive, today);
      return true;
    } catch (_) {
      return true;
    }
  }

  // ===================== cloud push =====================
  /// Refreshes the newest temp-folder copy on Google Drive. GitHub is *not*
  /// touched here: this path runs on every sale (throttled to ~45 s), and git
  /// stores every version forever, so committing here would bloat the repo past
  /// repair. GitHub is committed by the daily heavy pass and by manual backups.
  Future<void> _pushSnapshotToCloud({bool archive = false}) async {
    try {
      String? snapshot = _lastLocalSnapshot;
      if (snapshot == null || !File(snapshot).existsSync()) {
        snapshot = await _writeLocalSnapshot();
      }
      if (snapshot == null || !File(snapshot).existsSync()) {
        return;
      }

      // GitHub is the only cloud destination. Google Drive has been removed.
      if (archive) {
        await pushSnapshotToGithub(snapshotPath: snapshot, archive: archive);
      }
    } catch (e) {
      _lastError = e.toString();
      developer.log('cloud push failed: $e', name: 'BackupService');
    }
  }

  static Future<ShopSettings?> _safeSettings() async {
    try {
      return await DatabaseService().getShopSettings();
    } catch (_) {
      return null;
    }
  }

  static String _time(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  // ===================== Google Drive =====================
  static const String _prefsDriveFileId = 'gdrive_backup_file_id';

  /// Uploads (or replaces) the backup in Google Drive. When the same file
  /// already exists in the folder it is updated in place, which is much
  /// faster than creating a new copy every time.
  Future<bool> uploadBackupToGoogleDrive({
    required String backupFilePath,
    required String accessToken,
    String? folderId,
    String? fileName,
  }) async {
    try {
      _lastError = null;
      if (accessToken.trim().isEmpty) {
        _lastError = 'Google Drive access token is empty';
        return false;
      }

      final file = File(backupFilePath);
      if (!file.existsSync()) {
        _lastError = 'Backup file does not exist: $backupFilePath';
        return false;
      }

      final name = (fileName == null || fileName.trim().isEmpty)
          ? p.basename(backupFilePath)
          : fileName.trim();
      final targetFolder =
          (folderId == null || folderId.trim().isEmpty)
              ? defaultGoogleDriveFolderId
              : folderId.trim();

      final fileId = await _findDriveFileId(
        accessToken: accessToken,
        name: name,
        folderId: targetFolder,
      );

      final bytes = await file.readAsBytes();
      final headers = {'Authorization': 'Bearer ${accessToken.trim()}'};

      if (fileId != null) {
        final request = http.Request(
          'PATCH',
          Uri.parse('$mediaUpdateUrl/$fileId?uploadType=media'),
        )
          ..headers.addAll(headers)
          ..bodyBytes = bytes;
        final response = await request.send();
        if (response.statusCode >= 200 && response.statusCode < 300) {
          _publishStatus((s) => s.copyWith(
                lastDrivePushAt: DateTime.now(),
                clearDriveError: true,
              ));
          return true;
        }
        final text = await response.stream.bytesToString();
        // A stale id means the file was deleted on Drive: drop it and retry
        // once as a fresh upload.
        if (response.statusCode == 404 || response.statusCode == 410) {
          await _forgetDriveFileId();
          final created = await _createDriveFile(
            accessToken: accessToken,
            name: name,
            folderId: targetFolder,
            bytes: bytes,
          );
          if (created) {
            _publishStatus((s) => s.copyWith(
                  lastDrivePushAt: DateTime.now(),
                  clearDriveError: true,
                ));
          }
          return created;
        }
        _lastError = 'Google Drive upload failed (${response.statusCode}): $text';
        _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
        return false;
      }

      final created = await _createDriveFile(
        accessToken: accessToken,
        name: name,
        folderId: targetFolder,
        bytes: bytes,
      );
      if (created) {
        _publishStatus((s) => s.copyWith(
              lastDrivePushAt: DateTime.now(),
              clearDriveError: true,
            ));
      }
      return created;
    } catch (e) {
      _lastError = e.toString();
      _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
      return false;
    }
  }

  Future<bool> _createDriveFile({
    required String accessToken,
    required String name,
    required String folderId,
    required List<int> bytes,
  }) async {
    final metadata = {'name': name, 'parents': [folderId]};
    final boundary =
        'boundary_${DateTime.now().millisecondsSinceEpoch}_${name.hashCode.abs()}';
    final bodyBytes = <int>[];
    bodyBytes.addAll(utf8.encode('--$boundary\r\n'));
    bodyBytes.addAll(
      utf8.encode('Content-Type: application/json; charset=UTF-8\r\n\r\n'),
    );
    bodyBytes.addAll(utf8.encode(jsonEncode(metadata)));
    bodyBytes.addAll(utf8.encode('\r\n'));
    bodyBytes.addAll(utf8.encode('--$boundary\r\n'));
    bodyBytes.addAll(
      utf8.encode('Content-Type: application/octet-stream\r\n\r\n'),
    );
    bodyBytes.addAll(bytes);
    bodyBytes.addAll(utf8.encode('\r\n--$boundary--\r\n'));

    final request = http.Request('POST', Uri.parse(multipartUploadUrl))
      ..headers['Authorization'] = 'Bearer ${accessToken.trim()}'
      ..headers['Content-Type'] = 'multipart/related; boundary=$boundary'
      ..bodyBytes = bodyBytes;

    final response = await request.send();
    if (response.statusCode >= 200 && response.statusCode < 300) {
      final text = await response.stream.bytesToString();
      try {
        final id = (jsonDecode(text) as Map<String, dynamic>)['id'] as String?;
        if (id != null) await _rememberDriveFileId(id);
      } catch (_) {}
      return true;
    }
    final text = await response.stream.bytesToString();
    _lastError = 'Google Drive upload failed (${response.statusCode}): $text';
    _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
    return false;
  }

  /// Locates the backup file in the Drive folder. The id is remembered so this
  /// is normally a single shared-preferences read instead of a web request.
  Future<String?> _findDriveFileId({
    required String accessToken,
    required String name,
    required String folderId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cached = prefs.getString(_prefsDriveFileId);
      if (cached != null && cached.isNotEmpty) {
        return cached;
      }
    } catch (_) {}

    try {
      final q = "name = '$name' and '$folderId' in parents and trashed = false";
      final uri = Uri.parse(googleDriveApiUrl).replace(
        queryParameters: {'q': q, 'fields': 'files(id,name)', 'pageSize': '5'},
      );
      final response = await http.get(
        uri,
        headers: {'Authorization': 'Bearer ${accessToken.trim()}'},
      );
      if (response.statusCode == 200) {
        final files =
            (jsonDecode(response.body) as Map<String, dynamic>)['files'] as List?;
        if (files != null && files.isNotEmpty) {
          final id = (files.first as Map<String, dynamic>)['id'] as String?;
          if (id != null) {
            await _rememberDriveFileId(id);
            return id;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _rememberDriveFileId(String id) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsDriveFileId, id);
    } catch (_) {}
  }

  Future<void> _forgetDriveFileId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefsDriveFileId);
    } catch (_) {}
  }

  // ===================== Google Drive credentials =====================
  static const String _prefsDriveRefreshToken = 'gdrive_refresh_token';
  static const String _prefsDriveClientId = 'gdrive_client_id';
  static const String _prefsDriveClientSecret = 'gdrive_client_secret';

  /// Saves the optional durable Drive credentials (encrypted). When all three
  /// are present the app mints a fresh access token automatically before every
  /// upload, so Drive keeps working without re-pasting a short-lived token.
  Future<void> setDriveOAuth({
    required String clientId,
    required String clientSecret,
    required String refreshToken,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final secure = SecureStorageService();
      final entries = <String, String>{
        // Locked fields cannot be changed from Settings: the OAuth client is
        // built into the app, and once the refresh token is baked in it is
        // locked too. Whatever is not locked can still be entered (once).
        if (BackupService.clientId.isEmpty) _prefsDriveClientId: clientId,
        if (BackupService.clientSecret.isEmpty)
          _prefsDriveClientSecret: clientSecret,
        if (BackupService.driveRefreshToken.isEmpty)
          _prefsDriveRefreshToken: refreshToken,
      };
      for (final entry in entries.entries) {
        final value = entry.value.trim();
        // Blank means "keep whatever is already saved", so saving the form
        // never wipes a working credential.
        if (value.isEmpty) continue;
        await prefs.setString(entry.key, secure.encryptString(value));
      }
    } catch (_) {}
  }

  /// The decrypted durable Drive credentials. Built-in values (the app's own
  /// OAuth client) always win over anything stored, and empty strings mean the
  /// piece is not configured yet.
  Future<Map<String, String>> loadDriveOAuth() async {
    var storedClientId = '';
    var storedSecret = '';
    var storedRefresh = '';
    try {
      final prefs = await SharedPreferences.getInstance();
      final secure = SecureStorageService();
      storedClientId =
          secure.decryptString(prefs.getString(_prefsDriveClientId) ?? '') ?? '';
      storedSecret = secure
              .decryptString(prefs.getString(_prefsDriveClientSecret) ?? '') ??
          '';
      storedRefresh = secure
              .decryptString(prefs.getString(_prefsDriveRefreshToken) ?? '') ??
          '';
    } catch (_) {}
    return {
      'clientId': clientId.isNotEmpty ? clientId : storedClientId,
      'clientSecret': clientSecret.isNotEmpty ? clientSecret : storedSecret,
      'refreshToken':
          driveRefreshToken.isNotEmpty ? driveRefreshToken : storedRefresh,
    };
  }

  /// True when a full refresh-token set is saved.
  Future<bool> hasDriveRefreshCredentials() async {
    final oauth = await loadDriveOAuth();
    return oauth['clientId']!.isNotEmpty &&
        oauth['clientSecret']!.isNotEmpty &&
        oauth['refreshToken']!.isNotEmpty;
  }

  // In-memory cache of the minted access token (valid ~1 hour). Re-minting on
  // every transaction would hammer Google's token endpoint for no reason.
  String? _driveAccessTokenCache;
  DateTime? _driveAccessTokenExpiry;

  /// Exchanges the saved refresh token for a fresh access token, caching it
  /// until shortly before it expires. Returns null when no refresh credentials
  /// are configured or Google rejects them.
  Future<String?> _refreshDriveAccessToken() async {
    final cachedToken = _driveAccessTokenCache;
    final cachedExpiry = _driveAccessTokenExpiry;
    if (cachedToken != null &&
        cachedExpiry != null &&
        DateTime.now().isBefore(cachedExpiry)) {
      return cachedToken;
    }
    try {
      final oauth = await loadDriveOAuth();
      final oauthClientId = oauth['clientId']!;
      final oauthClientSecret = oauth['clientSecret']!;
      final refreshToken = oauth['refreshToken']!;
      if (oauthClientId.isEmpty ||
          oauthClientSecret.isEmpty ||
          refreshToken.isEmpty) {
        return null;
      }
      final response = await http.post(
        Uri.parse('https://oauth2.googleapis.com/token'),
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'client_id': oauthClientId,
          'client_secret': oauthClientSecret,
          'refresh_token': refreshToken,
          'grant_type': 'refresh_token',
        },
      );
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final token = data['access_token'] as String?;
        if (token != null && token.trim().isNotEmpty) {
          final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 3600;
          _driveAccessTokenCache = token.trim();
          // Refresh a couple of minutes early so a push never races expiry.
          final safe = expiresIn > 180 ? expiresIn - 120 : expiresIn;
          _driveAccessTokenExpiry =
              DateTime.now().add(Duration(seconds: safe));
          return token.trim();
        }
      }
      _lastError = 'Google Drive token refresh failed '
          '(${response.statusCode}): ${response.body}';
      _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
    } catch (e) {
      _lastError = 'Google Drive token refresh failed: $e';
      _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
    }
    return null;
  }

  /// Whether Drive should be attempted: the admin toggle is on, or durable
  /// credentials exist (baked into the app, or saved once).
  Future<bool> driveEnabledFor(ShopSettings? settings) async {
    if (builtInDriveConfigured) return true;
    if (settings?.enableGoogleDriveBackup ?? false) return true;
    return hasDriveRefreshCredentials();
  }

  /// The Drive folder to upload into (the configured folder, else the shared
  /// default).
  String driveFolderFor(ShopSettings? settings) {
    final folder = settings?.googleDriveFolderId.trim() ?? '';
    return folder.isEmpty ? defaultGoogleDriveFolderId : folder;
  }

  /// The best access token for a Drive upload: a freshly minted one from the
  /// saved refresh token when configured, otherwise the pasted access token.
  Future<String?> driveAccessToken(ShopSettings? settings) async {
    final refreshed = await _refreshDriveAccessToken();
    if (refreshed != null) return refreshed;
    if (settings == null) return null;
    final raw =
        SecureStorageService().decryptString(settings.googleDriveAccessToken);
    return (raw != null && raw.trim().isNotEmpty) ? raw.trim() : null;
  }

  /// Whether Google Drive has any usable credential saved.
  Future<bool> driveReady(ShopSettings? settings) async {
    if (await hasDriveRefreshCredentials()) return true;
    if (settings == null) return false;
    final raw =
        SecureStorageService().decryptString(settings.googleDriveAccessToken);
    return raw != null && raw.trim().isNotEmpty;
  }

  // ===================== in-app Drive connect =====================
  /// Loopback port used for the one-time "Connect Google Drive" consent. The
  /// same value must be registered as an Authorized redirect URI on the OAuth
  /// client (https://console.cloud.google.com/apis/credentials).
  static const int driveRedirectPort = 8765;
  static String get driveRedirectUri =>
      'http://127.0.0.1:$driveRedirectPort/';

  /// Opens [url] in the user's default browser.
  ///
  /// On Windows this must NOT go through `cmd /c start`: cmd treats every `&`
  /// in an OAuth URL as a command separator, so the browser only received the
  /// part before the first `&` and Google answered with
  /// "Required parameter is missing: response_type". Calling the protocol
  /// handler directly passes the whole URL through untouched.
  Future<void> openInBrowser(String url) async {
    try {
      if (Platform.isWindows) {
        try {
          await Process.start(
            'rundll32',
            ['url.dll,FileProtocolHandler', url],
            mode: ProcessStartMode.detached,
          );
        } catch (_) {
          // Fallback: run cmd but escape what cmd would otherwise swallow.
          final escaped = url.replaceAll('^', '^^').replaceAll('&', '^&');
          await Process.start(
            'cmd',
            ['/c', 'start', '', escaped],
            mode: ProcessStartMode.detached,
          );
        }
      } else if (Platform.isMacOS) {
        await Process.start('open', [url], mode: ProcessStartMode.detached);
      } else {
        await Process.start('xdg-open', [url], mode: ProcessStartMode.detached);
      }
    } catch (e) {
      _lastError = 'Could not open the browser: $e';
    }
  }

  /// The Google OAuth consent URL. Pure and testable so that a missing required
  /// parameter (which Google rejects with invalid_request) is caught by a test.
  static Uri buildDriveAuthUrl({
    required String clientId,
    required String redirectUri,
    required String state,
    String scope = 'https://www.googleapis.com/auth/drive',
  }) {
    return Uri.parse('https://accounts.google.com/o/oauth2/v2/auth')
        .replace(queryParameters: {
      'client_id': clientId,
      'redirect_uri': redirectUri,
      'response_type': 'code',
      'scope': scope,
      'access_type': 'offline',
      'prompt': 'consent',
      'include_granted_scopes': 'true',
      'state': state,
    });
  }

  /// Runs the one-time Google consent flow and stores the durable refresh token.
  /// The browser is opened via [onAuthUrl]; the app listens on a loopback port
  /// for the redirected authorization code and exchanges it for a refresh token.
  /// After this succeeds, Drive uploads renew themselves forever with no manual
  /// token handling. Returns true when a refresh token was saved.
  Future<bool> connectGoogleDriveAccount({
    required void Function(String url) onAuthUrl,
    Duration timeout = const Duration(minutes: 8),
  }) async {
    final oauth = await loadDriveOAuth();
    final oauthClientId = oauth['clientId']!;
    final oauthClientSecret = oauth['clientSecret']!;
    if (oauthClientId.isEmpty || oauthClientSecret.isEmpty) {
      _lastError = 'No Drive OAuth client is configured.';
      return false;
    }

    HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4,
          driveRedirectPort);
    } catch (e) {
      _lastError = 'Could not open the local callback port '
          '$driveRedirectPort (is another copy of the app already running?): $e';
      _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
      return false;
    }

    final state = _randomOAuthState();
    final authUrl = buildDriveAuthUrl(
      clientId: oauthClientId,
      redirectUri: driveRedirectUri,
      state: state,
    );

    onAuthUrl(authUrl.toString());

    try {
      final code = await _awaitOAuthCode(server, state).timeout(timeout);
      if (code == null) {
        _lastError = 'Google Drive authorization was not completed.';
        _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
        return false;
      }
      final refreshToken = await _exchangeCodeForRefreshToken(
        code: code,
        clientId: oauthClientId,
        clientSecret: oauthClientSecret,
      );
      if (refreshToken == null) return false;
      await setDriveOAuth(
        clientId: '',
        clientSecret: '',
        refreshToken: refreshToken,
      );
      _lastError = null;
      _publishStatus((s) => s.copyWith(lastDriveError: null));
      return true;
    } catch (e) {
      _lastError = 'Google Drive authorization failed: $e';
      _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
      return false;
    } finally {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
  }

  static String _randomOAuthState() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
    return base64Url.encode(bytes);
  }

  /// Serves the loopback callback until an authorization code (with the matching
  /// state) arrives, then answers the browser with a small "close this tab" page.
  Future<String?> _awaitOAuthCode(HttpServer server, String expectedState) async {
    await for (final request in server) {
      final params = request.uri.queryParameters;
      final code = params['code'];
      final error = params['error'];
      final stateOk =
          params['state'] == null || params['state'] == expectedState;
      final ok = code != null && code.isNotEmpty && stateOk;
      final body = ok
          ? '<!doctype html><html><head><meta charset="utf-8">'
              '<title>Randil Grocery POS</title></head>'
              '<body style="font-family:Segoe UI,Arial;padding:48px;text-align:center">'
              '<h2>Google Drive connected</h2>'
              '<p>You can close this window and return to Randil Grocery POS.</p>'
              '</body></html>'
          : '<!doctype html><html><head><meta charset="utf-8">'
              '<title>Randil Grocery POS</title></head>'
              '<body style="font-family:Segoe UI,Arial;padding:48px;text-align:center">'
              '<h2>Could not connect</h2>'
              '<p>${error ?? 'Authorization was not completed.'} '
              'Return to Randil Grocery POS and try again.</p>'
              '</body></html>';
      try {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.html
          ..write(body);
        await request.response.close();
      } catch (_) {}
      if (ok) return code;
      if (error != null) return null;
    }
    return null;
  }

  Future<String?> _exchangeCodeForRefreshToken({
    required String code,
    required String clientId,
    required String clientSecret,
  }) async {
    try {
      final response = await http.post(
        Uri.parse('https://oauth2.googleapis.com/token'),
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'code': code,
          'client_id': clientId,
          'client_secret': clientSecret,
          'redirect_uri': driveRedirectUri,
          'grant_type': 'authorization_code',
        },
      );
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final access = data['access_token'] as String?;
        if (access != null && access.trim().isNotEmpty) {
          final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 3600;
          _driveAccessTokenCache = access.trim();
          final safe = expiresIn > 180 ? expiresIn - 120 : expiresIn;
          _driveAccessTokenExpiry =
              DateTime.now().add(Duration(seconds: safe));
        }
        final refresh = data['refresh_token'] as String?;
        if (refresh != null && refresh.trim().isNotEmpty) {
          return refresh.trim();
        }
        _lastError = 'Google did not return a refresh token. Remove the app\'s '
            'access at https://myaccount.google.com/permissions and try again.';
      } else {
        _lastError = 'Google token exchange failed (${response.statusCode}): '
            '${response.body}';
      }
      _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
    } catch (e) {
      _lastError = 'Google token exchange failed: $e';
      _publishStatus((s) => s.copyWith(lastDriveError: _lastError));
    }
    return null;
  }

  // ===================== GitHub =====================
  static const String githubOwner = 'randilgrocery-Store';
  static const String githubRepo = 'Randil-Grocery';
  static const String githubBranch = 'main';
  static const String _githubApiBase =
      'https://api.github.com/repos/$githubOwner/$githubRepo';
  static const String _prefsGithubEnabled = 'github_backup_enabled';

  /// Public raw URL of the fixed-name cloud copy. The repo is public, so the
  /// app can always pull the newest database back without any token â€” which is
  /// what makes "restore from GitHub" work on a fresh PC.
  static String get githubRawBackupUrl =>
      'https://raw.githubusercontent.com/$githubOwner/$githubRepo/'
      '$githubBranch/$githubFolder/$githubFileName';

  String? _githubSyncPath;
  String? _githubToken;

  String? get githubSyncPath => _githubSyncPath;

  /// Optional GitHub personal-access token. When the client machine does not
  /// have git installed, backups are still pushed through the GitHub REST API
  /// using this token, so the GitHub backup works everywhere.
  String? get githubToken => _githubToken;

  /// Developer-PC fallback repo. Only ever exists on a machine that has this
  /// project checked out; a real client install has no such folder, which is
  /// exactly why [githubReady] must also accept a saved token. Overridable in
  /// tests so the "not configured" path can be exercised anywhere.
  @visibleForTesting
  static String devRepoFallback = r'D:\Randil Grocery POS';

  /// Whether a GitHub push can actually run on this machine right now: a saved
  /// token (the REST route, works without git) or a resolvable local repo clone
  /// (the git route). When this is false, GitHub uploads silently do nothing â€”
  /// the Settings screen warns about it instead of letting it fail in the dark.
  bool get githubReady {
    final token = _githubToken;
    if (token != null && token.trim().isNotEmpty) return true;
    final path = _githubSyncPath;
    if (path != null && path.isNotEmpty && Directory(path).existsSync()) {
      return true;
    }
    try {
      if (Directory(devRepoFallback).existsSync() &&
          Directory(p.join(devRepoFallback, '.git')).existsSync()) {
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<void> loadGithubCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _githubSyncPath = prefs.getString('github_repo_path');
      final enc = prefs.getString('github_token');
      _githubToken = (enc == null || enc.isEmpty)
          ? null
          : SecureStorageService().decryptString(enc);
    } catch (_) {}
  }

  Future<void> setGithubToken(String token) async {
    _githubToken = token.trim().isEmpty ? null : token.trim();
    final prefs = await SharedPreferences.getInstance();
    if (_githubToken == null) {
      await prefs.remove('github_token');
    } else {
      await prefs.setString(
        'github_token',
        SecureStorageService().encryptString(_githubToken!),
      );
    }
  }

  Future<void> loadGithubSyncPath() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _githubSyncPath = prefs.getString('github_repo_path');
    } catch (_) {}
  }

  Future<void> setGithubSyncPath(String path) async {
    _githubSyncPath = path.trim().isEmpty ? null : path.trim();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_githubSyncPath == null) {
        await prefs.remove('github_repo_path');
      } else {
        await prefs.setString('github_repo_path', _githubSyncPath!);
      }
    } catch (_) {}
  }

  static Future<bool> isGithubBackupEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_prefsGithubEnabled) ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> setGithubBackupEnabled(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefsGithubEnabled, value);
    } catch (_) {}
  }

  /// Locate the local clone of the GitHub backup repo. Uses the folder set in
  /// settings; falls back to the known development location.
  Future<String?> _resolveGithubRepo() async {
    if (_githubSyncPath != null && _githubSyncPath!.isNotEmpty) {
      return Directory(_githubSyncPath!).existsSync()
          ? _githubSyncPath
          : null;
    }
    try {
      if (Directory(devRepoFallback).existsSync() &&
          Directory(p.join(devRepoFallback, '.git')).existsSync()) {
        return devRepoFallback;
      }
    } catch (_) {}
    return null;
  }

  /// Copies the snapshot into the GitHub repo's backup folder and pushes it
  /// (git when the machine has git, otherwise the GitHub REST API). The cloud
  /// file keeps one fixed name so each push is a quick replace, and an hourly
  /// dated copy is kept for history when [archive] is true.
  Future<bool> pushSnapshotToGithub({
    String? snapshotPath,
    bool archive = false,
  }) async {
    _lastError = null;
    try {
      if (!await isGithubBackupEnabled()) {
        _lastCloudStatus = 'GitHub backup is switched off.';
        return false;
      }
      if (_githubSyncPath == null && _githubToken == null) {
        _githubSyncPath = await _prefsString('github_repo_path');
        final enc = await _prefsString('github_token');
        _githubToken =
            (enc == null || enc.isEmpty) ? null : SecureStorageService().decryptString(enc);
      }

      final String snap;
      if (snapshotPath != null && File(snapshotPath).existsSync()) {
        snap = snapshotPath;
      } else {
        final created = await _writeLocalSnapshot();
        if (created == null) {
          _lastError = 'Backup copy could not be created for GitHub push.';
          return false;
        }
        snap = created;
      }

      final repo = await _resolveGithubRepo();
      if (repo != null) {
        final pushed = await _pushViaGit(snap, repo, archive: archive);
        if (pushed || _lastError != 'GitHub git not available on this machine.') {
          if (pushed) {
            _publishStatus((s) => s.copyWith(
                  lastGithubPushAt: DateTime.now(),
                  clearGithubError: true,
                ));
          }
          return pushed;
        }
        // git unavailable - fall through to the REST API.
      }

      if (_githubToken == null || _githubToken!.trim().isEmpty) {
        _lastError = repo == null
            ? 'GitHub backup folder is not set and no GitHub key is saved.'
            : 'git is not available on this machine and no GitHub key is saved.';
        _publishStatus((s) => s.copyWith(lastGithubError: _lastError));
        return false;
      }

      final pushed = await _pushViaRest(snap, archive: archive);
      if (pushed) {
        _publishStatus((s) => s.copyWith(
              lastGithubPushAt: DateTime.now(),
              clearGithubError: true,
            ));
        _lastCloudStatus = 'GitHub updated ${_time(DateTime.now())}';
      } else {
        _publishStatus((s) => s.copyWith(lastGithubError: _lastError));
      }
      return pushed;
    } catch (e) {
      _lastError = e.toString();
      _publishStatus((s) => s.copyWith(lastGithubError: _lastError));
      return false;
    }
  }

  Future<String?> _prefsString(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(key);
    } catch (_) {
      return null;
    }
  }

  Future<bool> _pushViaGit(String snap, String repo, {bool archive = false}) async {
    final backupsDir = Directory(p.join(repo, githubFolder));
    if (!backupsDir.existsSync()) {
      backupsDir.createSync(recursive: true);
    }

    File(snap).copySync(p.join(backupsDir.path, githubFileName));
    if (archive) {
      File(snap).copySync(
        p.join(backupsDir.path, 'daily_${_dayStamp(DateTime.now())}.db'),
      );
    }
    _prune(backupsDir, keep: dailyBackupsToKeep, prefix: 'daily_');
    // Legacy hourly archives left by older versions.
    _prune(backupsDir, keep: 90, prefix: 'pos_');

    final now = DateTime.now().toLocal();
    final stamp =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}';

    Future<ProcessResult?> runGit(List<String> args) async {
      try {
        return await Process.run('git', args, workingDirectory: repo);
      } catch (_) {
        return null;
      }
    }

    // Commit the fresh snapshot on whatever branch is checked out, then push
    // that branch's tip to the remote's main. Pushing the local `main` branch
    // by name silently stopped working once the checkout moved to another
    // branch: the backup stayed committed locally and never reached GitHub.
    final add = await runGit(['add', '-A', githubFolder]);
    if (add == null) {
      _lastError = 'GitHub git not available on this machine.';
      return false;
    }
    final commit = await runGit(['commit', '-m', 'db backup $stamp']);
    if (commit == null) {
      _lastError = 'GitHub git not available on this machine.';
      return false;
    }
    final status = await runGit(['status', '--porcelain', '--', githubFolder]);
    final dirty = status == null ? '' : '${status.stdout}'.trim();
    if (dirty.isNotEmpty) {
      // The snapshot is still uncommitted (git config or hook problem), so a
      // push now would upload an older copy - surface the real reason instead.
      final detail = ('${commit.stdout}\n${commit.stderr}').trim();
      _lastError =
          detail.isEmpty ? 'git commit failed.' : 'git commit failed: $detail';
      return false;
    }
    final push = await runGit(['push', 'origin', 'HEAD:main']);
    if (push == null) {
      _lastError = 'GitHub git not available on this machine.';
      return false;
    }
    if (push.exitCode != 0) {
      _lastError = 'git push failed with exit code ${push.exitCode}.';
      return false;
    }
    return true;
  }

  Future<bool> _pushViaRest(String snap, {bool archive = false}) async {
    final bytes = await File(snap).readAsBytes();
    final headers = {
      'Authorization': 'Bearer ${_githubToken!.trim()}',
      'Accept': 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
    };

    final uploaded =
        await _putGithubFile(headers, '$githubFolder/$githubFileName', bytes,
            'db backup ${DateTime.now().toLocal()}');
    if (!uploaded) {
      return false;
    }

    if (archive) {
      await _putGithubFile(
        headers,
        '$githubFolder/daily_${_dayStamp(DateTime.now())}.db',
        bytes,
        'db archive ${DateTime.now().toLocal()}',
      );
      await _pruneViaRest(headers);
    }
    return true;
  }

  Future<bool> _putGithubFile(
    Map<String, String> headers,
    String path,
    List<int> bytes,
    String message,
  ) async {
    try {
      // Existing file? Fetch its sha so we can overwrite it.
      String? sha;
      final existing = await http.get(
        Uri.parse('$_githubApiBase/contents/$path'),
        headers: headers,
      );
      if (existing.statusCode == 200) {
        final decoded = jsonDecode(existing.body) as Map<String, dynamic>;
        sha = decoded['sha'] as String?;
      } else if (existing.statusCode != 404) {
        _lastError = 'GitHub check failed (${existing.statusCode}).';
        return false;
      }

      final put = await http.put(
        Uri.parse('$_githubApiBase/contents/$path'),
        headers: {...headers, 'Content-Type': 'application/json'},
        body: jsonEncode({
          'message': message,
          'content': base64Encode(bytes),
          'branch': 'main',
          if (sha != null) 'sha': sha,
        }),
      );
      if (put.statusCode != 200 && put.statusCode != 201) {
        _lastError = 'GitHub upload failed (${put.statusCode}): ${put.body}';
        return false;
      }
      return true;
    } catch (e) {
      _lastError = e.toString();
      return false;
    }
  }

  Future<void> _pruneViaRest(Map<String, String> headers) async {
    try {
      final list = await http.get(
        Uri.parse('$_githubApiBase/contents/$githubFolder'),
        headers: headers,
      );
      if (list.statusCode != 200) return;
      final items = jsonDecode(list.body) as List;
      final files = items
          .whereType<Map<String, dynamic>>()
          .where((f) => (f['name'] as String? ?? '').endsWith('.db'))
          .toList()
        ..sort((a, b) => (a['name'] as String).compareTo(b['name'] as String));
      while (files.length > dailyBackupsToKeep) {
        final oldest = files.removeAt(0);
        final sha = oldest['sha'] as String?;
        final name = oldest['name'] as String;
        if (sha == null) continue;
        await http.delete(
          Uri.parse('$_githubApiBase/contents/$githubFolder/$name'),
          headers: {...headers, 'Content-Type': 'application/json'},
          body: jsonEncode({
            'message': 'prune old db backup $name',
            'sha': sha,
            'branch': 'main',
          }),
        );
      }
    } catch (_) {}
  }

  // ===================== restore from GitHub =====================
  /// Prefix of a staged restore file. [DatabaseService] consumes it on the very
  /// next launch, before the database is opened, so the swap can never race a
  /// live SQLite connection (which is what makes an in-place restore unreliable
  /// on Windows). The timestamp in the name lets an old staging file expire
  /// instead of silently rolling back newer sales.
  static const String pendingRestorePrefix = 'restore_pending_';

  /// A staged restore older than this is ignored and deleted.
  static const Duration pendingRestoreMaxAge = Duration(hours: 6);

  /// Downloads the newest cloud database from GitHub, verifies it is a healthy
  /// RandilPOS database, and stages it to be swapped in on the next launch.
  ///
  /// The repo is public, so this needs no token. A saved token is used when
  /// present (higher rate limit, and it keeps working if the repo is ever made
  /// private).
  Future<bool> stageRestoreFromGithub() async {
    _lastError = null;
    try {
      final bytes = await _downloadGithubBackupBytes();
      if (bytes == null) return false;

      final livePath = await DatabaseService().getDatabasePath();
      final dir = Directory(p.dirname(livePath));
      if (!dir.existsSync()) dir.createSync(recursive: true);

      // Clear any earlier staging file so only the newest one can apply.
      for (final f in dir.listSync().whereType<File>()) {
        final name = p.basename(f.path);
        if (name.startsWith(pendingRestorePrefix) && name.endsWith('.db')) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }

      final stamp = DateTime.now().millisecondsSinceEpoch;
      final staged = File(p.join(dir.path, '$pendingRestorePrefix$stamp.db'));
      await staged.writeAsBytes(bytes, flush: true);

      if (!await isValidDatabaseCopy(staged.path)) {
        try {
          staged.deleteSync();
        } catch (_) {}
        _lastError ??=
            'The newest copy on GitHub is not a valid RandilPOS database.';
        return false;
      }

      _lastCloudStatus =
          'Backup downloaded from GitHub - restart RandilPOS to restore it.';
      return true;
    } catch (e) {
      _lastError = 'Could not download the backup from GitHub: $e';
      return false;
    }
  }

  /// Fetches the raw bytes of the fixed-name cloud copy.
  Future<List<int>?> _downloadGithubBackupBytes() async {
    await loadGithubCredentials();
    final token = _githubToken?.trim();
    final path = '$githubFolder/$githubFileName';
    try {
      final http.Response resp;
      if (token != null && token.isNotEmpty) {
        resp = await http.get(
          Uri.parse('$_githubApiBase/contents/$path'),
          headers: {
            'Authorization': 'Bearer $token',
            'Accept': 'application/vnd.github.raw',
            'X-GitHub-Api-Version': '2022-11-28',
          },
        ).timeout(const Duration(seconds: 60));
      } else {
        // Cache-buster: never let a proxy hand back yesterday's copy.
        resp = await http.get(
          Uri.parse(
            '$githubRawBackupUrl?t=${DateTime.now().millisecondsSinceEpoch}',
          ),
        ).timeout(const Duration(seconds: 60));
      }
      if (resp.statusCode == 404) {
        _lastError = 'No cloud backup exists on GitHub yet.';
        return null;
      }
      if (resp.statusCode != 200) {
        _lastError = 'GitHub download failed (HTTP ${resp.statusCode}).';
        return null;
      }
      if (resp.bodyBytes.length < 8192) {
        _lastError = 'The file on GitHub is too small to be a real database.';
        return null;
      }
      return resp.bodyBytes;
    } catch (e) {
      _lastError = 'GitHub download failed: $e';
      return null;
    }
  }

  /// True only when [path] is a healthy SQLite file that actually contains the
  /// RandilPOS tables. SQLite is asked to verify it, so a truncated or corrupt
  /// download can never replace the live database.
  Future<bool> isValidDatabaseCopy(String path) async {
    final file = File(path);
    if (!file.existsSync() || file.lengthSync() < 8192) return false;

    // Cheapest check first: the 16-byte SQLite file header.
    try {
      final raf = file.openSync();
      final header = raf.readSync(16);
      raf.closeSync();
      if (String.fromCharCodes(header) != 'SQLite format 3\u0000') return false;
    } catch (_) {
      return false;
    }

    try {
      sqfliteFfiInit();
      // An integrity check reads the whole file. Keep it on the backup
      // isolate too: a pending restore is checked during startup, and on the
      // shared isolate that check would queue in front of the first login.
      final db = await snapshotDatabaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      try {
        final integrity = await db.rawQuery('PRAGMA integrity_check');
        final verdict = integrity.isEmpty
            ? ''
            : '${integrity.first.values.first}'.toLowerCase();
        if (verdict != 'ok') return false;

        final tables = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'table'",
        );
        final names = tables.map((r) => '${r['name']}').toSet();
        return names.contains('sales') && names.contains('products');
      } finally {
        await db.close();
      }
    } catch (_) {
      return false;
    }
  }

  // ===================== long-term local backups =====================
  Future<Directory?> _prepareWritableDirectory(String path) async {
    final dir = Directory(path);
    try {
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      return _writable(dir.path) ? dir : null;
    } catch (_) {
      return null;
    }
  }

  /// Check if backup is needed
  Future<bool> isBackupNeeded() async {
    final prefs = await SharedPreferences.getInstance();
    final lastBackupTime = prefs.getInt('last_backup_timestamp') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;

    return (now - lastBackupTime) > (backupIntervalDays * 24 * 60 * 60 * 1000);
  }

  /// Record that a backup cycle ran.
  Future<bool> performBackup(String databasePath) async {
    try {
      final dbFile = File(databasePath);
      if (!dbFile.existsSync()) {
        return false;
      }

      final backupName =
          'randil_pos_backup_${DateTime.now().toIso8601String()}.db';
      final backupSize = dbFile.lengthSync();

      final prefs = await SharedPreferences.getInstance();
      final backups = prefs.getStringList('backup_history') ?? [];

      backups.add(jsonEncode({
        'name': backupName,
        'size': backupSize,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'path': databasePath,
        'status': 'pending_upload',
      }));

      if (backups.length > 30) {
        backups.removeAt(0);
      }

      await prefs.setStringList('backup_history', backups);
      await prefs.setInt(
          'last_backup_timestamp', DateTime.now().millisecondsSinceEpoch);

      return true;
    } catch (e) {
      return false;
    }
  }

  /// Clean up old backup records (older than the retention window, ~2 years)
  Future<bool> cleanupOldBackups() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final backups = prefs.getStringList('backup_history') ?? [];

      final now = DateTime.now().millisecondsSinceEpoch;
      final retentionMs = autoDeleteDays * 24 * 60 * 60 * 1000;

      final filteredBackups = backups.where((backup) {
        final data = jsonDecode(backup);
        final backupTime = data['timestamp'] as int;
        return (now - backupTime) < retentionMs;
      }).toList();

      await prefs.setStringList('backup_history', filteredBackups);
      return true;
    } catch (e) {
      return false;
    }
  }

  /// Get local backup directory (long-term copies kept by the shop owner)
  Future<Directory> getBackupDirectory({String? customPath}) async {
    if (customPath != null && customPath.trim().isNotEmpty) {
      final configured =
          await _prepareWritableDirectory(customPath.trim());
      if (configured != null) {
        return configured;
      }
    }

    if (Platform.isWindows) {
      final preferred =
          await _prepareWritableDirectory(preferredWindowsBackupPath);
      if (preferred != null) {
        return preferred;
      }
    }

    final candidates = <String>[];
    try {
      final docDir = await getApplicationDocumentsDirectory();
      candidates.add(p.join(docDir.path, 'randil_backups'));
    } catch (_) {}

    try {
      final supportDir = await getApplicationSupportDirectory();
      candidates.add(p.join(supportDir.path, 'randil_backups'));
    } catch (_) {}

    try {
      final tempDir = await getTemporaryDirectory();
      candidates.add(p.join(tempDir.path, 'randil_backups'));
    } catch (_) {}

    for (final path in candidates) {
      final dir = await _prepareWritableDirectory(path);
      if (dir != null) {
        return dir;
      }
    }

    throw const FileSystemException(
      'Unable to create a writable backup directory in any fallback location',
    );
  }

  /// Save an encrypted long-term backup in the chosen folder.
  Future<String?> saveLocalBackup(
    String databasePath, {
    String? customPath,
  }) async {
    try {
      _lastError = null;
      await DatabaseService().database;

      var sourcePath = databasePath;
      var dbFile = File(sourcePath);
      if (!dbFile.existsSync()) {
        sourcePath = await DatabaseService().getDatabasePath();
        dbFile = File(sourcePath);
      }

      if (!dbFile.existsSync()) {
        _lastError = 'Database file not found at $sourcePath';
        return null;
      }

      final backupDir = await getBackupDirectory(customPath: customPath);
      final timestamp = DateTime.now().toIso8601String().replaceAll(':', '-');
      final backupFileName = 'backup_$timestamp.db';
      final backupPath = p.join(backupDir.path, backupFileName);
      final tempPath = '$backupPath.tmp';

      var backupCreated = await _vacuumIntoDedicated(sourcePath, tempPath);
      if (!backupCreated) {
        // Retry writable on the backup isolate before touching the till's
        // connection (some SQLite builds reject read-only VACUUM INTO).
        backupCreated = await _vacuumIntoWith(
          snapshotDatabaseFactory,
          sourcePath,
          tempPath,
          readOnly: false,
        );
      }
      if (!backupCreated) {
        // Last resort only: the shared connection can stall a live sale.
        try {
          final db = await DatabaseService().database;
          final escapedTemp = tempPath.replaceAll("'", "''");
          await db.execute("VACUUM INTO '$escapedTemp'");
          backupCreated = File(tempPath).existsSync();
        } catch (_) {
          backupCreated = false;
        }
      }

      if (!backupCreated) {
        try {
          await dbFile.copy(tempPath);
          backupCreated = File(tempPath).existsSync();
        } catch (_) {
          backupCreated = false;
        }
      }

      if (!backupCreated) {
        _lastError = 'Backup file was not created at $tempPath';
        return null;
      }

      final secure = SecureStorageService();
      final encrypted = secure.encryptFile(tempPath, backupPath);
      try {
        File(tempPath).deleteSync();
      } catch (_) {}

      if (!encrypted || !File(backupPath).existsSync()) {
        _lastError =
            'Backup could not be encrypted. No plaintext backup was written.';
        return null;
      }

      final backupFile = File(backupPath);

      final prefs = await SharedPreferences.getInstance();
      final localBackups = prefs.getStringList('local_backups') ?? [];

      localBackups.add(jsonEncode({
        'name': backupFileName,
        'path': backupPath,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'size': backupFile.lengthSync(),
        'location': backupDir.path,
      }));

      // Keep ~2 years of daily durable copies: prune the folder and the record
      // list so neither grows without bound.
      final trimmed = localBackups.length > dailyBackupsToKeep
          ? localBackups.sublist(localBackups.length - dailyBackupsToKeep)
          : localBackups;
      await prefs.setStringList('local_backups', trimmed);
      _prune(backupDir, keep: dailyBackupsToKeep, prefix: 'backup_');

      return backupPath;
    } catch (e) {
      _lastError = e.toString();
      return null;
    }
  }

  /// The folder long-term encrypted backups land in on this machine â€” the
  /// durable local fallback that never depends on the cloud. Resolved exactly
  /// the way [saveLocalBackup] resolves it, so Settings can show the real
  /// location instead of guessing.
  Future<String> effectiveLocalBackupPath({String? customPath}) async {
    try {
      final dir = await getBackupDirectory(customPath: customPath);
      return dir.path;
    } catch (_) {
      return preferredWindowsBackupPath;
    }
  }

  /// Guarantees a durable encrypted local backup exists, writing one when the
  /// newest is older than [maxAge]. The hourly cycle already does this; running
  /// it at startup means a PC that is switched off again within seconds still
  /// leaves a recoverable copy. Returns the new file path when it wrote one, or
  /// null when a fresh copy already existed (or the write failed).
  Future<String?> ensureRecentLocalBackup({
    String? customPath,
    Duration maxAge = const Duration(hours: 6),
  }) async {
    final age = await _newestLocalBackupAge();
    if (age != null && age < maxAge) return null;
    final dbPath = await DatabaseService().getDatabasePath();
    return saveLocalBackup(dbPath, customPath: customPath);
  }

  /// Age of the newest long-term local backup recorded in preferences, or null
  /// when none is recorded / the list cannot be read.
  Future<Duration?> _newestLocalBackupAge() async {
    final newest = await newestLocalBackupAt();
    return newest == null ? null : DateTime.now().difference(newest);
  }

  /// When the newest long-term (encrypted) local backup was written, or null
  /// when none has been recorded yet. Used by Settings to show the owner that a
  /// durable copy really exists.
  Future<DateTime?> newestLocalBackupAt() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getStringList('local_backups') ?? const [];
      DateTime? newest;
      for (final entry in raw) {
        try {
          final data = jsonDecode(entry) as Map<String, dynamic>;
          final ts = data['timestamp'];
          if (ts is! int) continue;
          final at = DateTime.fromMillisecondsSinceEpoch(ts);
          if (newest == null || at.isAfter(newest)) newest = at;
        } catch (_) {}
      }
      return newest;
    } catch (_) {
      return null;
    }
  }

  /// The single backup pass used by both the automatic cycle and the one manual
  /// "Backup Now" button: a crash-safe temp copy, an encrypted durable local
  /// copy, a GitHub push, and a Google Drive push (when enabled). Keeping one
  /// path means automatic and manual backups can never diverge or skip a
  /// destination.
  Future<BackupRunResult> _fullBackupPass({
    required String databasePath,
    ShopSettings? settings,
    bool archive = false,
    bool force = false,
  }) async {
    final effective = settings ?? await _safeSettings();
    _lastError = null;
    // The heavy, history-growing work (encrypted local copy + cloud upload) runs
    // on the daily/forced pass only. The 15-minute temp copy still runs, so
    // recent recovery is always current.
    final heavy = archive || force;
    // Only the main (server) PC owns the cloud copy. A cashier PC is a client
    // whose database mirrors the server; if both uploaded they would race on the
    // same Google Drive file and GitHub commit. Local copies are written on every
    // PC regardless.
    final cloudOwner = effective?.isServerMode == true;

    // 1. Crash-safe copy in the temp folder.
    final tempSnapshot = await _writeLocalSnapshot();

    // 2. Encrypted durable copy in the shop's own backup folder.
    String? localBackupPath;
    if (heavy) {
      localBackupPath = await saveLocalBackup(
        databasePath,
        customPath: effective?.backupLocalPath,
      );
    }
    final localErr = _lastError;
    final localSaved = localBackupPath != null || tempSnapshot != null;
    final source = tempSnapshot ?? localBackupPath;

    // 3. GitHub (git when available, otherwise the REST token). Committed once a
    // day from the main PC only: git stores every version forever, so committing
    // on every sale/hour would grow the repo by GBs a year and break the backup.
    var githubOk = false;
    String? githubErr;
    if (!cloudOwner) {
      // Not the main PC: this machine keeps its local copies only.
    } else if (source != null) {
      if (heavy) {
        githubOk = await pushSnapshotToGithub(
          snapshotPath: source,
          archive: archive,
        );
        githubErr = githubOk ? null : _lastError;
      }
    } else {
      githubErr = 'No snapshot was available to push to GitHub.';
    }

    // GitHub only: Google Drive has been removed from the product, so the
    // cloud copy lives in the GitHub repo (one dated commit per day).
    if (localBackupPath != null) {
      await performBackup(databasePath);
    }

    return BackupRunResult(
      localSaved: localSaved,
      githubUploaded: githubOk,
      driveConfigured: false,
      driveUploaded: false,
      localPath: localBackupPath ?? tempSnapshot,
      message: localSaved
          ? githubErr
          : (localErr ?? 'Backup creation failed'),
    );
  }

  /// One full manual backup: local + GitHub + Google Drive.
  Future<BackupRunResult> backupNowDetailed({
    required String databasePath,
    required ShopSettings settings,
  }) =>
      _fullBackupPass(
        databasePath: databasePath,
        settings: settings,
        archive: true,
        force: true,
      );

  Future<bool> backupNow({
    required String databasePath,
    required ShopSettings settings,
  }) async {
    final result = await backupNowDetailed(
      databasePath: databasePath,
      settings: settings,
    );
    return result.isSuccess;
  }

  /// Get storage space warnings
  Future<String?> getStorageWarning({String? customPath}) async {
    try {
      final backupDir = await getBackupDirectory(customPath: customPath);
      final files = backupDir.listSync();

      double totalSize = 0;
      for (var file in files) {
        if (file is File) {
          totalSize += await file.length();
        }
      }

      final sizeInGB = totalSize / (1024 * 1024 * 1024);

      if (sizeInGB > 1.0) {
        return 'Storage warning: Backups using ${sizeInGB.toStringAsFixed(2)}GB. Consider cleaning old backups.';
      }

      if (sizeInGB > 0.5) {
        return 'Storage notice: Backups using ${sizeInGB.toStringAsFixed(2)}GB.';
      }

      return null;
    } catch (e) {
      return null;
    }
  }

  /// Decodes a LOCAL backup file and stages it to be swapped in on the next
  /// launch.
  ///
  /// Writing over the live database while the app is running is exactly what
  /// makes an in-place restore unreliable on Windows: SQLite still holds the
  /// file open (and its WAL sidecars), so the restore can be silently undone
  /// â€” or worse, leave the shop with a corrupt database. Decoding into a
  /// `restore_pending_*.db` file lets [DatabaseService] apply it at the next
  /// start, **before** the database is opened, which is the same path the
  /// cloud restore already uses. A safety copy of the current database is
  /// taken automatically at that point.
  ///
  /// Local backups are DPAPI-encrypted for the current Windows user; older
  /// ones are plaintext. Both are accepted.
  Future<bool> stageLocalRestore(String backupPath) async {
    _lastError = null;
    try {
      final backupFile = File(backupPath);
      if (!backupFile.existsSync()) {
        _lastError = 'Backup file not found: $backupPath';
        return false;
      }

      final livePath = await DatabaseService().getDatabasePath();
      final dir = Directory(p.dirname(livePath));
      if (!dir.existsSync()) dir.createSync(recursive: true);

      // Clear any earlier staging file so only this one can apply.
      for (final f in dir.listSync().whereType<File>()) {
        final name = p.basename(f.path);
        if (name.startsWith(pendingRestorePrefix) && name.endsWith('.db')) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }

      final stamp = DateTime.now().millisecondsSinceEpoch;
      final staged = File(p.join(dir.path, '$pendingRestorePrefix$stamp.db'));

      if (!SecureStorageService().decryptFile(backupPath, staged.path)) {
        try {
          staged.deleteSync();
        } catch (_) {}
        _lastError ??= 'This backup could not be decoded â€” it may have been '
            'created for another Windows user.';
        return false;
      }

      if (!await isValidDatabaseCopy(staged.path)) {
        try {
          staged.deleteSync();
        } catch (_) {}
        _lastError ??= 'That file is not a valid RandilPOS database.';
        return false;
      }

      return true;
    } catch (e) {
      _lastError = 'Could not prepare the restore: $e';
      return false;
    }
  }

  /// Get all local backups
  Future<List<Map<String, dynamic>>> getLocalBackups() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final backups = prefs.getStringList('local_backups') ?? [];

      return backups
          .map((backup) => jsonDecode(backup) as Map<String, dynamic>)
          .toList()
          .reversed
          .toList();
    } catch (e) {
      return [];
    }
  }

  /// Delete old backups manually
  Future<bool> deleteOldBackups({
    int olderThanDays = autoDeleteDays,
    String? customPath,
  }) async {
    try {
      final backupDir = await getBackupDirectory(customPath: customPath);
      final files = backupDir.listSync();
      final now = DateTime.now();

      for (var file in files) {
        if (file is File) {
          final stat = file.statSync();
          final fileAge = now.difference(stat.modified);

          if (fileAge.inDays > olderThanDays) {
            await file.delete();
          }
        }
      }

      return true;
    } catch (e) {
      return false;
    }
  }

  // ===================== schedules =====================
  /// The local hour the daily cloud backup runs: 6 PM.
  static const int dailyCloudBackupHour = 18;

  Timer? _dailyCloudTimer;
  Timer? _snapshotTimer;

  /// Arms the once-a-day cloud backup (GitHub + Drive) at [dailyCloudBackupHour]
  /// and schedules a catch-up shortly after launch when the PC was off at that
  /// hour, or on a fresh install. Local copies run continuously elsewhere.
  void _scheduleDailyCloudBackup(
    String databasePath, {
    ShopSettings? settings,
  }) {
    _dailyCloudTimer?.cancel();

    final now = DateTime.now();
    final dueToday =
        DateTime(now.year, now.month, now.day, dailyCloudBackupHour);
    final runAt =
        dueToday.isAfter(now) ? dueToday : dueToday.add(const Duration(days: 1));

    // One-shot timers, re-armed each day, keep the wall-clock time correct even
    // across DST and system clock changes.
    _dailyCloudTimer = Timer(runAt.difference(now), () {
      _runDailyCloudBackup(databasePath, settings: settings);
      _scheduleDailyCloudBackup(databasePath, settings: settings);
    });

    unawaited(_maybeCatchUpDailyBackup(databasePath, settings: settings));
  }

  /// Backs up shortly after launch when the app started after 6 PM without a run
  /// yet today, or when the very first daily backup has never happened.
  Future<void> _maybeCatchUpDailyBackup(
    String databasePath, {
    ShopSettings? settings,
  }) async {
    var neverRan = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      neverRan = prefs.getString(_prefsLastDailyArchive) == null;
    } catch (_) {}
    if (neverRan || DateTime.now().hour >= dailyCloudBackupHour) {
      Timer(const Duration(seconds: 90), () {
        _runDailyCloudBackup(databasePath, settings: settings);
      });
    }
  }

  /// How long the once-a-day cloud pass may take before it is abandoned.
  ///
  /// A slow or dead internet connection used to hold this open indefinitely.
  /// Because the pass shares the database file with the screens, a stuck upload
  /// could leave the shop's first open of a new day frozen â€” nothing could be
  /// touched at the login screen. It now gives up after this long and stays out
  /// of the way; the day's marker is only set once the pass actually starts, so
  /// a run abandoned here is retried on the next launch.
  static const Duration _dailyPassTimeout = Duration(minutes: 3);

  /// The once-a-day cloud pass: local copy + dated history + GitHub + Drive, via
  /// the exact same [_fullBackupPass] the manual button uses so the two paths can
  /// never diverge. Guarded so it truly runs once per calendar day.
  ///
  /// Runs entirely in the background and is time-limited, so the shop never
  /// waits for it: a slow connection can only cost the backup, never the till.
  Future<void> _runDailyCloudBackup(
    String databasePath, {
    ShopSettings? settings,
  }) async {
    if (!await _claimDailyArchive()) return;
    try {
      _lastCloudStatus = 'Daily backup running...';
      // Re-read settings so a credential or folder change made in Settings takes
      // effect on the next run without a restart.
      final effective = await _safeSettings() ?? settings;
      await _fullBackupPass(
        databasePath: databasePath,
        settings: effective,
        archive: true,
        force: true,
      ).timeout(_dailyPassTimeout);
      await cleanupOldBackups();
    } catch (e) {
      _lastError = e.toString();
      _lastCloudStatus = 'Daily backup failed: $e';
    }
  }

  void startAutoBackup(String databasePath, {ShopSettings? settings}) {
    stopAutoBackup();
    // GitHub + Google Drive upload once a day at 6 PM (plus a launch catch-up).
    _scheduleDailyCloudBackup(databasePath, settings: settings);
    // Keep a fresh local copy every 15 minutes even when nothing is sold, so
    // GRNs, expenses and product edits are covered too. Routed through the
    // same coalescing pass as the per-write copies, so a timer tick that lands
    // during a bill cannot produce two snapshots at once.
    _snapshotTimer = Timer.periodic(const Duration(minutes: 15), (timer) async {
      await _runLocalSnapshotPass();
    });
  }

  void stopAutoBackup() {
    _dailyCloudTimer?.cancel();
    _dailyCloudTimer = null;
    _snapshotTimer?.cancel();
    _snapshotTimer = null;
  }

  /// Initialize backup system on app startup
  Future<void> initializeBackupSystem(
    String databasePath, {
    ShopSettings? settings,
  }) async {
    try {
      await loadGithubCredentials().timeout(const Duration(seconds: 15));
    } catch (e) {
      developer.log('backup credentials load failed: $e', name: 'BackupService');
    }

    // A copy is captured immediately on launch so the first cloud push always
    // has fresh data even if nothing changed after startup. It runs on the
    // backup SQLite isolate and is time-limited, so neither a stuck disk nor a
    // slow copy can hold the till open. The duration is written to the startup
    // log so a future "it froze again" report shows exactly how long it took.
    final snapshotWatch = Stopwatch()..start();
    StartupLog.info('launch snapshot starting');
    try {
      await _writeLocalSnapshot().timeout(const Duration(seconds: 45));
    } catch (e) {
      _lastError = e.toString();
      developer.log('launch snapshot failed: $e', name: 'BackupService');
    }
    StartupLog.info(
      'launch snapshot finished in ${snapshotWatch.elapsedMilliseconds}ms',
    );

    // The heavier steps below (a due full backup, the durable local copy and
    // pruning) are run detached and time-limited. They share the database file
    // with the screens, so awaiting them here could hold the shop's first login
    // of the day. Losing a backup pass is recoverable; freezing the till is not.
    unawaited(_runLaunchBackupSteps(databasePath, settings: settings));

    startAutoBackup(databasePath, settings: settings);
  }

  /// The heavier launch backup steps, kept off the startup path on purpose.
  ///
  /// Wrapped in a timeout so a slow disk or a stuck network call can never keep
  /// the app busy: the pass is simply abandoned and retried on the next launch.
  Future<void> _runLaunchBackupSteps(
    String databasePath, {
    ShopSettings? settings,
  }) async {
    try {
      // Give the operator time to log in and ring up the first bill before the
      // once-a-day durable copy starts reading and encrypting the whole
      // database. It still runs on every launch; it just starts later.
      await Future<void>.delayed(const Duration(seconds: 30));
      if (await isBackupNeeded()) {
        await performBackup(databasePath).timeout(_dailyPassTimeout);
      }

      // Guaranteed durable fallback: an encrypted backup in a persistent folder
      // is ensured on every launch, whether or not any cloud destination is set
      // up and whether or not a full backup cycle is "due". This is the copy the
      // shop can always recover from even if GitHub / Drive are unreachable.
      await ensureRecentLocalBackup(customPath: settings?.backupLocalPath)
          .timeout(_dailyPassTimeout);

      await cleanupOldBackups().timeout(_dailyPassTimeout);
    } catch (e) {
      // A backup failure must never surface as a broken shop.
      _lastError = e.toString();
      developer.log('launch backup step failed: $e', name: 'BackupService');
    }
  }

  // ===================== manual / legacy entry point =====================
  /// Run one full backup pass right now. Re-entrant calls are coalesced â€” if a
  /// pass is already running, exactly one more runs when it finishes.
  Future<void> backupAfterSale() async {
    await _runCloudPass();
  }
}

