import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../core/utils/app_paths.dart';

/// Metadata for a single local product image included in the Google Drive
/// photo backup manifest.
class ImageManifestEntry {
  const ImageManifestEntry({
    required this.fileName,
    required this.sizeBytes,
    required this.sha256Hash,
    required this.modifiedAtIso,
    this.driveFileId,
  });

  factory ImageManifestEntry.fromJson(Map<String, dynamic> json) =>
      ImageManifestEntry(
        fileName: json['fileName'] as String? ?? '',
        sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
        sha256Hash: json['sha256Hash'] as String? ?? '',
        modifiedAtIso: json['modifiedAtIso'] as String? ?? '',
        driveFileId: json['driveFileId'] as String?,
      );

  final String fileName;
  final int sizeBytes;
  final String sha256Hash;
  final String modifiedAtIso;
  final String? driveFileId;

  Map<String, dynamic> toJson() => {
        'fileName': fileName,
        'sizeBytes': sizeBytes,
        'sha256Hash': sha256Hash,
        'modifiedAtIso': modifiedAtIso,
        if (driveFileId != null) 'driveFileId': driveFileId,
      };
}

/// Summary of a planned or completed image sync/restore operation.
class ImageBackupReport {
  const ImageBackupReport({
    required this.localCount,
    required this.pendingUploads,
    required this.pendingDownloads,
    required this.authConfigured,
    required this.message,
  });

  final int localCount;
  final List<String> pendingUploads;
  final List<String> pendingDownloads;
  final bool authConfigured;
  final String message;
}

/// Structural service for backing up and restoring product photos in
/// `POS_Data/images/products/` to/from Google Drive.
///
/// NOTE: Per project plan, **Google Drive authentication is intentionally not
/// implemented yet**. All local manifest scanning, hashing, diffing, and folder
/// structure management work immediately and safely offline. Once you wire an
/// authenticated Drive client, plug it into [_uploadFile] / [_downloadFile].
class DriveImageBackupService {
  DriveImageBackupService._();

  static final DriveImageBackupService instance = DriveImageBackupService._();

  /// Target folder name inside Google Drive.
  static const String remoteFolderName = 'POS_Product_Images';

  /// Placeholder flag — will flip to true once Google Drive auth is wired.
  bool get isDriveAuthConfigured => false;

  /// Scans `POS_Data/images/products/`, builds a deterministic SHA-256
  /// manifest, and saves it to `POS_Data/backups/image_manifest.json`.
  Future<List<ImageManifestEntry>> buildLocalManifest({
    bool saveToDisk = true,
  }) async {
    final dir = AppPaths.productImagesDir;
    final entries = <ImageManifestEntry>[];

    if (!dir.existsSync()) {
      return entries;
    }

    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => _isImageFile(f.path))
        .toList()
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));

    for (final file in files) {
      final bytes = await file.readAsBytes();
      final hash = sha256.convert(bytes).toString();
      final stat = file.statSync();
      entries.add(
        ImageManifestEntry(
          fileName: p.basename(file.path),
          sizeBytes: bytes.length,
          sha256Hash: hash,
          modifiedAtIso: stat.modified.toIso8601String(),
        ),
      );
    }

    if (saveToDisk) {
      await _writeManifest(entries);
    }
    return entries;
  }

  /// Reads the last saved local image manifest, or an empty list if none.
  Future<List<ImageManifestEntry>> loadSavedManifest() async {
    final file = File(AppPaths.imageManifestPath);
    if (!file.existsSync()) return [];
    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final list = decoded['images'] as List<dynamic>? ?? const [];
      return list
          .whereType<Map<String, dynamic>>()
          .map(ImageManifestEntry.fromJson)
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// Compares local images against a previously saved or remote manifest to
  /// prepare an upload/download backup plan without requiring auth.
  Future<ImageBackupReport> planBackup({
    List<ImageManifestEntry>? remoteManifest,
  }) async {
    final local = await buildLocalManifest(saveToDisk: true);
    final remote = remoteManifest ?? await loadSavedManifest();

    final remoteByName = {for (final e in remote) e.fileName: e};
    final localByName = {for (final e in local) e.fileName: e};

    final pendingUploads = <String>[
      for (final entry in local)
        if (remoteByName[entry.fileName]?.sha256Hash != entry.sha256Hash)
          entry.fileName,
    ];

    final pendingDownloads = <String>[
      for (final entry in remote)
        if (!localByName.containsKey(entry.fileName)) entry.fileName,
    ];

    return ImageBackupReport(
      localCount: local.length,
      pendingUploads: pendingUploads,
      pendingDownloads: pendingDownloads,
      authConfigured: isDriveAuthConfigured,
      message: isDriveAuthConfigured
          ? 'Ready to sync images with Google Drive.'
          : 'Google Drive structure ready. Authentication is not connected yet.',
    );
  }

  /// Entry point for future Google Drive image upload once auth is provided.
  Future<ImageBackupReport> backupImagesToDrive() async {
    final plan = await planBackup();
    // Authentication & Drive API upload will be wired here when requested.
    return plan;
  }

  /// Entry point for future Google Drive image restore once auth is provided.
  Future<ImageBackupReport> restoreImagesFromDrive({
    List<ImageManifestEntry>? remoteManifest,
  }) async {
    final plan = await planBackup(remoteManifest: remoteManifest);
    // Authentication & Drive API download into AppPaths.productImagesDir
    // will be wired here when requested.
    return plan;
  }

  Future<void> _writeManifest(List<ImageManifestEntry> entries) async {
    final file = File(AppPaths.imageManifestPath);
    if (!file.parent.existsSync()) {
      await file.parent.create(recursive: true);
    }
    final payload = {
      'version': 1,
      'updatedAt': DateTime.now().toIso8601String(),
      'remoteFolder': remoteFolderName,
      'localDirectory': AppPaths.productImagesDir.path,
      'totalImages': entries.length,
      'images': entries.map((e) => e.toJson()).toList(),
    };
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(payload),
    );
  }

  bool _isImageFile(String path) {
    final ext = p.extension(path).toLowerCase();
    return ext == '.png' ||
        ext == '.jpg' ||
        ext == '.jpeg' ||
        ext == '.webp' ||
        ext == '.gif' ||
        ext == '.bmp';
  }
}
