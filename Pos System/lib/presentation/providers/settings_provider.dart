import 'package:flutter/material.dart';

import '../../core/utils/secure_storage.dart';
import '../../data/database/database_service.dart';
import '../../data/models/shop_settings.dart';

class SettingsProvider extends ChangeNotifier {
  final DatabaseService _dbService = DatabaseService();
  ShopSettings _settings = ShopSettings();

  ShopSettings get settings => _settings;

  Future<void> loadSettings() async {
    _settings = await _dbService.getShopSettings();
    notifyListeners();
  }

  Future<void> updateSettings(ShopSettings settings) async {
    await _dbService.updateShopSettings(settings);
    _settings = settings;
    notifyListeners();
  }

  Future<void> updateShopName(String name) async {
    await updateSettings(_settings.copyWith(shopName: name));
  }

  Future<void> updateAddress(String address) async {
    await updateSettings(_settings.copyWith(address: address));
  }

  Future<void> updatePhone(String phone) async {
    await updateSettings(_settings.copyWith(phone: phone));
  }

  Future<void> updateEmail(String email) async {
    await updateSettings(_settings.copyWith(email: email));
  }

  Future<void> updateCurrency(String currency) async {
    await updateSettings(_settings.copyWith(currency: currency));
  }

  Future<void> updateTaxSettings(bool enable, double percentage) async {
    // Tax is not used for this shop; kept as a no-op for compatibility.
  }

  Future<void> updatePrinterSettings(String name, bool enable) async {
    await updateSettings(
      _settings.copyWith(printerName: name, enablePrinting: enable),
    );
  }

  Future<void> updateCashDrawerSettings({
    bool? enabled,
    int? pin,
    int? pulseOnMs,
    int? pulseOffMs,
    String? printerName,
    bool? openOnCardOnly,
  }) async {
    await updateSettings(
      _settings.copyWith(
        cashDrawerEnabled: enabled,
        cashDrawerPin: pin,
        cashDrawerPulseOnMs: pulseOnMs,
        cashDrawerPulseOffMs: pulseOffMs,
        cashDrawerPrinterName: printerName,
        cashDrawerOpenOnCardOnly: openOnCardOnly,
      ),
    );
  }

  Future<void> updateBackupSettings({
    required String backupLocalPath,
    required bool enableGoogleDriveBackup,
    required String googleDriveAccessToken,
    required String googleDriveFolderId,
    required String googleDriveAdminEmail,
  }) async {
    final secure = SecureStorageService();
    await updateSettings(
      _settings.copyWith(
        backupLocalPath: backupLocalPath,
        enableGoogleDriveBackup: enableGoogleDriveBackup,
        googleDriveAccessToken:
            secure.encryptString(googleDriveAccessToken),
        googleDriveFolderId: googleDriveFolderId,
        googleDriveAdminEmail: googleDriveAdminEmail,
      ),
    );
  }

  /// Updates only the local backup folder, leaving every other backup field
  /// untouched. The Backup screen no longer exposes Google Drive, so it must
  /// never clobber the stored Drive fields.
  Future<void> updateLocalBackupPath(String backupLocalPath) async {
    await updateSettings(_settings.copyWith(backupLocalPath: backupLocalPath));
  }

  Future<void> updateNetworkSettings({
    bool? isServerMode,
    int? networkPort,
    String? serverIpFallback,
    bool? useAutoDiscovery,
  }) async {
    await updateSettings(
      _settings.copyWith(
        isServerMode: isServerMode,
        networkPort: networkPort,
        serverIpFallback: serverIpFallback,
        useAutoDiscovery: useAutoDiscovery,
      ),
    );
  }

  Future<void> updateScaleBarcodeSettings({
    bool? enabled,
    String? prefix,
    int? length,
    int? itemLength,
    bool? priceMode,
    bool? checkDigit,
  }) async {
    await updateSettings(
      _settings.copyWith(
        scaleBarcodeEnabled: enabled,
        scaleBarcodePrefix: prefix,
        scaleBarcodeLength: length,
        scaleBarcodeItemLength: itemLength,
        scaleBarcodePriceMode: priceMode,
        scaleBarcodeCheckDigit: checkDigit,
      ),
    );
  }
}
