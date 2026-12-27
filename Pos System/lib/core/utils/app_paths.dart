import 'dart:io';

import 'package:path/path.dart' as p;

/// Single source of truth for all local folders created and used by the POS.
///
/// Layout created automatically beside the installed Windows executable
/// (falling back to `%LOCALAPPDATA%\NewShopPOS\POS_Data` only if the install
/// directory is read-only, e.g. under `C:\Program Files`):
///
/// ```text
/// <InstallDir>/
///   new_shop_pos.exe
///   POS_Data/
///     database/
///       new_shop_pos.db      # Main local SQLite database (text backup -> Supabase)
///       snapshots/           # Automatic rotating local .db snapshots
///     images/
///       products/            # Product photos (photo backup -> Google Drive)
///     backups/               # Exported local backups & recovery manifests
///     logs/
///       startup.log          # Startup diagnostics
/// ```
class AppPaths {
  AppPaths._();

  static const String dataFolderName = 'POS_Data';
  static const String databaseFileName = 'new_shop_pos.db';

  static Directory? _dataRoot;
  static bool _isPortable = true;

  /// True when `POS_Data` sits directly beside the installed executable.
  static bool get isPortable => _isPortable;

  /// Root `POS_Data` directory. Always exists when writable.
  static Directory get dataRoot => _dataRoot ?? _resolveAndCreateRoot();

  static Directory get databaseDir => _ensureDir(p.join(dataRoot.path, 'database'));
  static Directory get snapshotsDir =>
      _ensureDir(p.join(databaseDir.path, 'snapshots'));
  static Directory get imagesDir => _ensureDir(p.join(dataRoot.path, 'images'));
  static Directory get productImagesDir =>
      _ensureDir(p.join(imagesDir.path, 'products'));
  static Directory get backupsDir => _ensureDir(p.join(dataRoot.path, 'backups'));
  static Directory get logsDir => _ensureDir(p.join(dataRoot.path, 'logs'));

  static String get databasePath => p.join(databaseDir.path, databaseFileName);
  static String get startupLogPath => p.join(logsDir.path, 'startup.log');
  static String get imageManifestPath =>
      p.join(backupsDir.path, 'image_manifest.json');

  /// Ensures the entire folder structure exists and copies any legacy data
  /// from `%LOCALAPPDATA%\NewShopPOS` on first run (without deleting the old
  /// copy).
  static Directory initialize() {
    final root = _resolveAndCreateRoot();
    // Touch every subfolder so the complete directory tree is created right
    // away even on a brand-new installation.
    databaseDir;
    snapshotsDir;
    productImagesDir;
    backupsDir;
    logsDir;
    _migrateLegacyDataIfNeeded();
    return root;
  }

  /// Structured snapshot of all local paths for Settings / Backup screens.
  static Map<String, String> describeLayout() => {
        'mode': _isPortable ? 'Portable (same folder as app)' : 'Fallback (LocalAppData)',
        'dataRoot': dataRoot.path,
        'databaseFile': databasePath,
        'snapshotsDir': snapshotsDir.path,
        'productImagesDir': productImagesDir.path,
        'backupsDir': backupsDir.path,
        'logsDir': logsDir.path,
        'imageManifest': imageManifestPath,
      };

  static Directory _resolveAndCreateRoot() {
    // 1. Preferred: `<exe_dir>/POS_Data` so the database and images travel
    //    inside the exact same folder as the installed Windows software.
    try {
      final exeDir = File(Platform.resolvedExecutable).parent;
      final portable = Directory(p.join(exeDir.path, dataFolderName));
      if (_tryEnsureWritable(portable)) {
        _dataRoot = portable;
        _isPortable = true;
        return portable;
      }
    } catch (_) {
      // Fall through to LocalAppData if the executable path is protected.
    }

    // 2. Fallback: `%LOCALAPPDATA%\NewShopPOS\POS_Data` (e.g. if installed
    //    under a read-only directory like C:\Program Files).
    final localAppData = Platform.environment['LOCALAPPDATA']?.trim();
    final base = (localAppData == null || localAppData.isEmpty)
        ? Directory.systemTemp.path
        : localAppData;
    final fallback = Directory(p.join(base, 'NewShopPOS', dataFolderName));
    try {
      if (!fallback.existsSync()) {
        fallback.createSync(recursive: true);
      }
    } catch (_) {}
    _dataRoot = fallback;
    _isPortable = false;
    return fallback;
  }

  static bool _tryEnsureWritable(Directory dir) {
    try {
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      final probe = File(p.join(dir.path, '.write_probe'));
      probe.writeAsStringSync('ok', flush: true);
      if (probe.existsSync()) probe.deleteSync();
      return true;
    } catch (_) {
      return false;
    }
  }

  static Directory _ensureDir(String path) {
    final dir = Directory(path);
    try {
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
    } catch (_) {}
    return dir;
  }

  static Directory _legacyRoot() {
    final localAppData = Platform.environment['LOCALAPPDATA']?.trim();
    final base = (localAppData == null || localAppData.isEmpty)
        ? Directory.systemTemp.path
        : localAppData;
    return Directory(p.join(base, 'NewShopPOS'));
  }

  /// Safely copies data created by older builds into the new install-folder
  /// `POS_Data` tree on first run. Existing originals are never deleted.
  static void _migrateLegacyDataIfNeeded() {
    try {
      final legacy = _legacyRoot();
      if (!legacy.existsSync()) return;

      // Avoid copying onto ourselves when running in fallback mode.
      if (p.normalize(legacy.path).toLowerCase() ==
          p.normalize(dataRoot.path).toLowerCase()) {
        return;
      }

      // 1. Copy SQLite DB if new DB does not exist yet.
      final oldDb = File(p.join(legacy.path, databaseFileName));
      final newDb = File(databasePath);
      if (oldDb.existsSync() && !newDb.existsSync()) {
        oldDb.copySync(newDb.path);
      }

      // 2. Copy legacy product_images into images/products/ if missing.
      final oldImages = Directory(p.join(legacy.path, 'product_images'));
      if (oldImages.existsSync()) {
        final targetImages = productImagesDir;
        for (final entity in oldImages.listSync().whereType<File>()) {
          final name = p.basename(entity.path);
          final target = File(p.join(targetImages.path, name));
          if (!target.existsSync()) {
            entity.copySync(target.path);
          }
        }
      }
    } catch (_) {
      // Migration is strictly best-effort so startup can never fail.
    }
  }
}
