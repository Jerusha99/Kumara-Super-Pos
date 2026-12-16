import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../data/database/database_service.dart';
import '../../../data/services/backup_service.dart';
import '../../providers/settings_provider.dart';
import '../../theme/app_colors.dart';
import '../../widgets/custom_widgets.dart';
import '../../widgets/storage_warning_widget.dart';

class BackupManagementScreen extends StatefulWidget {
  const BackupManagementScreen({super.key, this.embedded = false});

  final bool embedded;

  @override
  State<BackupManagementScreen> createState() => _BackupManagementScreenState();
}

class _BackupManagementScreenState extends State<BackupManagementScreen> {
  final BackupService _backupService = BackupService();
  List<Map<String, dynamic>> _backups = [];
  String _storageUsage = 'Calculating...';
  String _backupDirectoryPath = 'Loading...';
  bool _isLoading = true;

  String get _configuredBackupPath {
    final settings = context.read<SettingsProvider>().settings;
    return settings.backupLocalPath;
  }

  bool get _isUsingProgramFilesTarget =>
      _backupDirectoryPath.toLowerCase().startsWith(
            BackupService.preferredWindowsBackupPath.toLowerCase(),
          );

  @override
  void initState() {
    super.initState();
    _loadBackups();
    _checkStorage();
    _loadBackupDirectoryPath();
  }

  Future<void> _loadBackupDirectoryPath() async {
    try {
      final dir = await _backupService.getBackupDirectory(
        customPath: _configuredBackupPath,
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _backupDirectoryPath = dir.path;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _backupDirectoryPath = 'Unable to detect backup folder';
      });
    }
  }

  Future<void> _loadBackups() async {
    setState(() => _isLoading = true);
    try {
      final backups = await _backupService.getLocalBackups();
      if (!mounted) return;
      setState(() {
        _backups = backups;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _isLoading = false);
      showTopSnackBar(context, 
        SnackBar(content: Text('Error loading backups: $e')),
      );
    }
  }

  Future<void> _checkStorage() async {
    try {
      final warning = await _backupService.getStorageWarning(
        customPath: _configuredBackupPath,
      );
      if (!mounted) return;
      if (warning != null) {
        setState(() => _storageUsage = warning);
        if (mounted) {
          showDialog(
            context: context,
            builder: (context) => StorageWarningDialog(
              message: warning,
              onDismiss: () => Navigator.pop(context),
              onCleanup: _cleanupOldBackups,
            ),
          );
        }
      } else {
        final dir = await _backupService.getBackupDirectory(
          customPath: _configuredBackupPath,
        );
        final files = dir.listSync();
        double totalSize = 0;
        for (var file in files) {
          if (file is File) {
            totalSize += await file.length();
          }
        }
        if (!mounted) return;
        setState(() {
          _storageUsage =
              '${(totalSize / (1024 * 1024)).toStringAsFixed(2)} MB';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _storageUsage = 'Unable to calculate');
    }
  }

  Future<void> _cleanupOldBackups() async {
    try {
      await _backupService.deleteOldBackups(
        customPath: _configuredBackupPath,
      );
      if (mounted) {
        showTopSnackBar(context, 
          const SnackBar(content: Text('Old backups cleaned up')),
        );
      }
      _loadBackups();
      _checkStorage();
    } catch (e) {
      if (mounted) {
        showTopSnackBar(context, 
          SnackBar(content: Text('Error cleaning backups: $e')),
        );
      }
    }
  }

  Future<void> _performBackup() async {
    final colors = context.appColors;
    try {
      setState(() => _isLoading = true);
      final dbPath = await DatabaseService().getDatabasePath();
      final settings = context.read<SettingsProvider>().settings;

      final result = await _backupService.backupNowDetailed(
        databasePath: dbPath,
        settings: settings,
      );

      if (mounted) {
        final text = result.localSaved
            ? (result.message == null
                ? result.summary
                : '${result.summary}\n${result.message}')
            : 'Backup failed: ${result.message ?? 'unknown error'}';
        showTopSnackBar(context, 
          SnackBar(
            content: Text(text),
            backgroundColor: result.localSaved
                ? colors.success
                : colors.warning,
          ),
        );
      }

      _loadBackups();
      _checkStorage();
    } catch (e) {
      if (mounted) {
        showTopSnackBar(context, 
          SnackBar(content: Text('Error creating backup: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _openBackupFolder() async {
    try {
      if (_backupDirectoryPath.startsWith('Unable')) {
        if (!mounted) {
          return;
        }
        showTopSnackBar(context, 
          const SnackBar(content: Text('Backup folder is not available yet')),
        );
        return;
      }

      final folder = Directory(_backupDirectoryPath);
      if (!folder.existsSync()) {
        if (!mounted) {
          return;
        }
        showTopSnackBar(context, 
          const SnackBar(content: Text('Backup folder does not exist')),
        );
        return;
      }

      await Process.run('explorer', [folder.path]);
    } catch (e) {
      if (!mounted) {
        return;
      }
      showTopSnackBar(context, 
        SnackBar(content: Text('Unable to open folder: $e')),
      );
    }
  }

  Future<void> _restoreBackup(String path) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Restore this backup?'),
        content: const Text(
            'ALL current data will be replaced by this backup. A safety copy of the current database is kept automatically. Continue?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Restore'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    try {
      final backupFile = File(path);
      if (!backupFile.existsSync()) {
        if (!mounted) return;
        showTopSnackBar(context,
            const SnackBar(content: Text('Backup file not found')));
        return;
      }

      // The backup is never copied over the live database while the app is
      // running — SQLite still holds that file open, so an in-place restore
      // can be silently undone or corrupt the data. It is decoded and staged
      // next to it instead, and DatabaseService swaps it in (taking a safety
      // copy of the current database first) on the very next launch.
      final backupService = BackupService();
      final ok = await backupService.stageLocalRestore(path);

      if (!mounted) return;
      if (ok) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Restore ready'),
            content: const Text(
                'The backup has been checked and is ready. Please close and reopen New Shop POS — the restore is applied automatically when it starts, and a safety copy of today\'s database is kept.'),
            actions: [
              ElevatedButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('OK'),
              ),
            ],
          ),
        );
      } else {
        showTopSnackBar(
          context,
          SnackBar(
            content: Text(backupService.lastError ??
                'Restore failed — backup may be corrupt'),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      showTopSnackBar(context, SnackBar(content: Text('Restore failed: $e')));
    }
  }

  /// Downloads the newest database from GitHub and stages it to be swapped in
  /// when the app restarts. The download is verified before it can replace the
  /// live database, and the current database is always kept as a safety copy.
  Future<void> _restoreFromGithub() async {
    final colors = context.appColors;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Restore from GitHub?'),
        content: const Text(
            'The newest backup is downloaded from the cloud and swapped in the '
            'next time New Shop POS starts. ALL current data will be replaced by '
            'that backup. A safety copy of the current database is kept '
            'automatically. Continue?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Download backup'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() => _isLoading = true);
    final ok = await _backupService.stageRestoreFromGithub();
    if (!mounted) return;
    setState(() => _isLoading = false);

    if (!ok) {
      showTopSnackBar(context,
        SnackBar(
          content: Text(
              _backupService.lastError ?? 'Could not restore from GitHub.'),
          backgroundColor: colors.warning,
        ),
      );
      return;
    }

    final restart = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Backup verified'),
        content: const Text(
            'The newest backup was downloaded and verified. New Shop POS must '
            'restart to apply it. Restart now?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Later'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Restart now'),
          ),
        ],
      ),
    );

    if (restart == true) {
      await _restartApp();
    } else if (mounted) {
      showTopSnackBar(context,
        SnackBar(
          content: const Text(
              'Restore prepared. Close New Shop POS completely and open it again to apply it.'),
          backgroundColor: colors.success,
        ),
      );
    }
  }

  Future<void> _restartApp() async {
    try {
      await Process.start(
        Platform.resolvedExecutable,
        const [],
        mode: ProcessStartMode.detached,
      );
    } catch (_) {}
    exit(0);
  }

  Future<void> _deleteBackup(String path) async {
    final colors = context.appColors;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Backup?'),
        content: const Text(
            'This action cannot be undone. The backup will be permanently deleted.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text('Delete', style: TextStyle(color: colors.danger)),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        final file = File(path);
        if (file.existsSync()) {
          await file.delete();
        }
        if (mounted) {
          showTopSnackBar(context, 
            const SnackBar(content: Text('Backup deleted')),
          );
        }
        _loadBackups();
        _checkStorage();
      } catch (e) {
        if (mounted) {
          showTopSnackBar(context, 
            SnackBar(content: Text('Error deleting backup: $e')),
          );
        }
      }
    }
  }

  /// Explains the backup schedule and whether this PC is the one that uploads to
  /// the cloud, so the shop never wonders how old the GitHub/Drive copy is.
  Widget _buildBackupPolicyCard() {
    final colors = context.appColors;
    final isServer = context.watch<SettingsProvider>().settings.isServerMode;
    final hour = BackupService.dailyCloudBackupHour;
    final timeLabel = hour == 0
        ? '12 AM'
        : hour < 12
            ? '$hour AM'
            : hour == 12
                ? '12 PM'
                : '${hour - 12} PM';
    final String cloudLine = isServer
        ? 'This PC is the main (server): it uploads to GitHub.'
        : 'This PC is a counter: it keeps local backups only. The main (server) '
            'PC uploads to GitHub.';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.accent.withOpacity(0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.accent.withOpacity(0.30)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.schedule, color: colors.accent, size: 18),
              SizedBox(width: 8),
              Text(
                'Backup schedule',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Local copy: after every sale and every 15 minutes.\n'
            'GitHub: once a day at $timeLabel (about 2 years kept).',
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 6),
          Text(
            cloudLine,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: isServer
                  ? colors.success
                  : colors.warning,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final content = _isLoading
        ? const Center(child: CircularProgressIndicator())
        : SingleChildScrollView(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildBackupHero(),
                const SizedBox(height: 16),
                _buildBackupPolicyCard(),
                const SizedBox(height: 16),
                if (!_isUsingProgramFilesTarget)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: colors.warning.withOpacity(0.1),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: colors.warning.withOpacity(0.35),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.info_outline, color: colors.warning),
                        SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Program Files is write-protected on this machine, so backups are saved in the fallback local folder shown below.',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (!_isUsingProgramFilesTarget) const SizedBox(height: 16),
                // Storage Info Card
                StorageInfoWidget(
                  storageUsage: _storageUsage,
                  backupCount: '${_backups.length}',
                  backupPath: _backupDirectoryPath,
                  onCopyPath: () async {
                    await Clipboard.setData(
                      ClipboardData(text: _backupDirectoryPath),
                    );
                    if (!mounted) {
                      return;
                    }
                    showTopSnackBar(context, 
                      SnackBar(
                        content: const Text('Backup folder path copied'),
                        backgroundColor: colors.success,
                      ),
                    );
                  },
                  onOpenFolder: _openBackupFolder,
                ),
                const SizedBox(height: 24),

                // Action Buttons
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    SizedBox(
                      width: 260,
                      child: ElevatedButton.icon(
                        onPressed: _performBackup,
                        icon: const Icon(Icons.backup),
                        label: const Text('Create Backup Now'),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            vertical: 12.0,
                          ),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 260,
                      child: OutlinedButton.icon(
                        onPressed: _restoreFromGithub,
                        icon: const Icon(Icons.cloud_download),
                        label: const Text('Restore from GitHub'),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            vertical: 12.0,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 220,
                      child: ElevatedButton.icon(
                        onPressed: _cleanupOldBackups,
                        icon: const Icon(Icons.delete_sweep),
                        label: const Text('Clean Old'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: colors.warning,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            vertical: 12.0,
                          ),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 220,
                      child: OutlinedButton.icon(
                        onPressed: _openBackupFolder,
                        icon: const Icon(Icons.folder_open),
                        label: const Text('Open Backup Folder'),
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            vertical: 12.0,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),

                // Backup List
                const Text(
                  'Backup History',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 12),
                if (_backups.isEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(vertical: 32.0),
                    child: const Center(
                      child: Text('No backups available'),
                    ),
                  )
                else
                  BackupListWidget(
                    backups: _backups,
                    onRestore: _restoreBackup,
                    onDelete: _deleteBackup,
                  ),
              ],
            ),
          );

    if (widget.embedded) {
      return content;
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Backup Management'),
        elevation: 0,
      ),
      body: content,
    );
  }

  Widget _buildBackupHero() {
    final colors = context.appColors;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            colors.primary,
            colors.primaryPressed.withOpacity(0.86),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: colors.primary.withOpacity(0.2),
            blurRadius: 14,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Backup Center',
            style: TextStyle(
              color: Colors.white,
              fontSize: 22,
              fontWeight: FontWeight.bold,
            ),
          ),
          SizedBox(height: 6),
          Text(
            'Manage local backup snapshots, storage footprint, and restore points.',
            style: TextStyle(color: Colors.white70, fontSize: 13),
          ),
        ],
      ),
    );
  }
}
