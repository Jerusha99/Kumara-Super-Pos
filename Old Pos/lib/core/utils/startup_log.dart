import 'dart:io';

/// A tiny startup log, written beside the app's data on every launch.
///
/// The shop's client PC could not open the app at all and the window never
/// appeared, leaving nothing to look at — the failure happened before any screen
/// existed. This records each step of [main] as it runs, and any error that
/// stops it, so the next failure is diagnosable instead of invisible.
///
/// It is deliberately dependency-free and best-effort: logging must never be the
/// reason the POS cannot start, so every write is swallowed.
class StartupLog {
  StartupLog._();

  static File? _file;
  static bool _ready = false;

  /// Where the log lives. `%LOCALAPPDATA%\RandilGroceryPOS\startup.log`, the
  /// same folder the database uses, so it is easy to find and easy to send.
  static File get _defaultFile {
    final base = Platform.environment['LOCALAPPDATA'] ??
        Directory.systemTemp.path;
    return File('$base\\RandilGroceryPOS\\startup.log');
  }

  /// Starts a fresh log. Called as the very first thing in `main`, so it also
  /// proves the Dart side of the app actually began to run.
  static void begin() {
    try {
      final file = _defaultFile;
      file.parent.createSync(recursive: true);
      // Keep the previous run for comparison, then start clean.
      final previous = File('${file.path}.previous');
      if (file.existsSync()) {
        file.copySync(previous.path);
      }
      file.writeAsStringSync(
        '--- Randil Grocery POS startup ${DateTime.now().toIso8601String()} '
        '---\n',
      );
      _file = file;
      _ready = true;
      info('app start (pid $pid)');
    } catch (_) {
      // No writable location: run without logging rather than fail to start.
    }
  }

  /// Records a step that began. Mirrors a start/finish pair around slow work.
  static void info(String message) => _write('INFO', message);

  /// Records a failure. Used by the guards in [main] so a startup crash is
  /// written down instead of vanishing.
  static void error(String message, [Object? error, StackTrace? stack]) {
    _write('ERROR', error == null ? message : '$message — $error');
    if (stack != null) {
      _write('STACK', stack.toString());
    }
  }

  static void _write(String level, String message) {
    if (!_ready || _file == null) return;
    try {
      _file!.writeAsStringSync(
        '${DateTime.now().toIso8601String()} [$level] $message\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {
      // A log write must never disturb the app.
    }
  }

  /// Path of the log, for a Settings screen to show or open. Null when logging
  /// could not be set up on this machine.
  static String? get path => _file?.path;

  /// One-line summary of a caught error, for the caller to both log and ignore.
  static String describe(Object error) {
    if (error is Error) return error.toString();
    return error.toString();
  }
}
