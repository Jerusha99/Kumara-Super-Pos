import 'dart:io';

import '../../core/utils/app_paths.dart';
import '../config/cloud_config.dart';
import 'drive_image_backup_service.dart';

/// Current health/readiness of the split backup architecture:
///  * **Local primary storage**: `<InstallDir>/POS_Data/` (database + images)
///  * **Text / structured backup**: Supabase (products, sales, customers, logs)
///  * **Image / photo backup**: Google Drive (`POS_Product_Images/`)
class RecoveryReadiness {
  const RecoveryReadiness({
    required this.isPortableFolder,
    required this.dataRootPath,
    required this.databaseExists,
    required this.localImageCount,
    required this.supabaseConfigured,
    required this.driveImagesAuthConfigured,
    required this.localLayout,
  });

  final bool isPortableFolder;
  final String dataRootPath;
  final bool databaseExists;
  final int localImageCount;
  final bool supabaseConfigured;
  final bool driveImagesAuthConfigured;
  final Map<String, String> localLayout;
}

/// Coordinates full PC-crash recovery structure across:
///  1. Local `POS_Data/` directory next to the installed Windows executable
///  2. **Supabase** backup/restore for structured text records
///  3. **Google Drive** backup/restore for product photos
///
/// NOTE: Authentication functions for Supabase & Google Drive are intentionally
/// NOT implemented here yet; this service provides the clean architecture and
/// local verification ready to connect when you specify the auth flow.
class CloudRecoveryService {
  CloudRecoveryService._();

  static final CloudRecoveryService instance = CloudRecoveryService._();

  bool get isSupabaseConfigured =>
      CloudConfig.url.isNotEmpty &&
      !CloudConfig.url.contains('<YOUR_') &&
      CloudConfig.anonKey.isNotEmpty &&
      !CloudConfig.anonKey.contains('<YOUR_');

  /// Inspects the local `POS_Data/` structure and returns readiness for
  /// Supabase (text data) and Google Drive (product images).
  Future<RecoveryReadiness> checkReadiness() async {
    AppPaths.initialize();
    final dbExists = File(AppPaths.databasePath).existsSync();
    final manifest = await DriveImageBackupService.instance.buildLocalManifest(
      saveToDisk: true,
    );

    return RecoveryReadiness(
      isPortableFolder: AppPaths.isPortable,
      dataRootPath: AppPaths.dataRoot.path,
      databaseExists: dbExists,
      localImageCount: manifest.length,
      supabaseConfigured: isSupabaseConfigured,
      driveImagesAuthConfigured:
          DriveImageBackupService.instance.isDriveAuthConfigured,
      localLayout: AppPaths.describeLayout(),
    );
  }

  /// Prepares a complete disaster-recovery snapshot structure:
  ///  * Local image manifest saved to `POS_Data/backups/image_manifest.json`
  ///  * Ready hook to upload text records to Supabase (auth not wired yet)
  ///  * Ready hook to upload photos to Google Drive (auth not wired yet)
  Future<ImageBackupReport> prepareFullBackupPlan() =>
      DriveImageBackupService.instance.backupImagesToDrive();

  /// Prepares a full PC-crash restore plan:
  ///  1. Ensure local `POS_Data/` folders exist next to the executable
  ///  2. Pull structured text data from Supabase (hook — auth not wired yet)
  ///  3. Pull product photos from Google Drive into `POS_Data/images/products/`
  Future<ImageBackupReport> prepareFullRestorePlan() async {
    AppPaths.initialize();
    return DriveImageBackupService.instance.restoreImagesFromDrive();
  }
}
