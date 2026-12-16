import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Keeps a blank or corrupt `shared_preferences.json` from stopping the POS
/// from opening.
///
/// The Windows implementation of `shared_preferences` reads its JSON file with
/// a bare `json.decode` and no error handling:
///
/// ```dart
/// final String stringMap = localDataFile.readAsStringSync();
/// if (stringMap.isNotEmpty) {
///   final Object? data = json.decode(stringMap); // throws on garbage
/// }
/// ```
///
/// So if the file is truncated (a hard power cut, or the app being killed
/// mid-write) Windows can leave it as a block of NUL bytes. `json.decode` then
/// throws `FormatException: Unexpected character (at character 1)` the next time
/// the app starts, and because this happens inside `SharedPreferences.getInstance()`
/// — which `main()` awaits *before* `runApp` — the window never opens at all.
/// The whole POS is dead over a settings file.
///
/// This runs before any preference is read. It only ever *renames* a file it has
/// proved unreadable; a healthy file is left completely untouched, and every
/// failure path is swallowed so the app still opens.
class PreferencesRecovery {
  PreferencesRecovery._();

  static const String _fileName = 'shared_preferences.json';

  /// The path Windows `shared_preferences` uses, for diagnostics/tests.
  static Future<File?> preferencesFile() async {
    try {
      final dir = await getApplicationSupportDirectory();
      return File('${dir.path}${Platform.pathSeparator}$_fileName');
    } catch (_) {
      return null;
    }
  }

  /// True when [text] is something `json.decode` can turn into a Map.
  static bool isUsable(String text) {
    if (text.trim().isEmpty) return false;
    try {
      final decoded = json.decode(text);
      return decoded is Map;
    } catch (_) {
      return false;
    }
  }

  /// Validates the stored preferences file and, when it is unusable, moves it
  /// aside so `SharedPreferences` recreates a clean empty one.
  ///
  /// Returns true when a broken file was set aside. Never throws: any problem
  /// here must not stop the POS from opening.
  ///
  /// The file is **renamed**, never deleted, so nothing is lost — an operator
  /// can inspect `shared_preferences.json.corrupt-<timestamp>` afterwards.
  static Future<bool> repairIfCorrupt({String reason = 'startup'}) async {
    try {
      final file = await preferencesFile();
      if (file == null) return false;
      return repairFile(file, reason: reason);
    } catch (_) {
      return false;
    }
  }

  /// The decision + quarantine step, on a known file.
  ///
  /// Split out from [repairIfCorrupt] so the exact behaviour can be driven
  /// against a real temp file in tests, since the real path comes from the OS.
  static bool repairFile(File file, {String reason = 'startup'}) {
    try {
      if (!file.existsSync()) return false;

      // Read bytes, not a string: NUL bytes decode to an empty/odd string and
      // the point is to inspect the raw content.
      final bytes = file.readAsBytesSync();
      if (bytes.isEmpty) return false;

      final text = utf8.decode(bytes, allowMalformed: true);
      if (isUsable(text)) return false;

      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .replaceAll('.', '-');
      final quarantined = File('${file.path}.corrupt-$reason-$stamp');
      try {
        file.renameSync(quarantined.path);
      } catch (_) {
        // If the rename fails (locked/permissions), leave the file alone rather
        // than risk destroying it; the caller still opens with defaults.
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}
