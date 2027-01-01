import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:window_manager/window_manager.dart';

import 'data/database/database_service.dart';
import 'data/services/backup_service.dart';
import 'data/services/supabase_sync_service.dart';
import 'core/utils/app_paths.dart';
import 'core/utils/preferences_recovery.dart';
import 'core/utils/startup_log.dart';
import 'presentation/providers/auth_provider.dart';
import 'presentation/providers/batch_provider.dart';
import 'presentation/providers/category_provider.dart';
import 'presentation/providers/customer_provider.dart';
import 'presentation/providers/payment_provider.dart';
import 'presentation/providers/activity_log_provider.dart';
import 'presentation/providers/product_provider.dart';
import 'presentation/providers/purchase_order_provider.dart';
import 'presentation/providers/expense_provider.dart';
import 'presentation/providers/grn_provider.dart';
import 'presentation/providers/network_provider.dart';
import 'presentation/providers/profit_loss_provider.dart';
import 'presentation/providers/refund_return_provider.dart';
import 'presentation/providers/reload_card_provider.dart';
import 'presentation/providers/repack_provider.dart';
import 'presentation/providers/reports_provider.dart';
import 'presentation/providers/sales_provider.dart';
import 'presentation/providers/settings_provider.dart';
import 'presentation/providers/supplier_provider.dart';
import 'presentation/providers/theme_provider.dart';
import 'presentation/providers/voice_greeting_provider.dart';
import 'presentation/providers/wastage_provider.dart';
import 'presentation/screens/auth/login_screen.dart';
import 'presentation/screens/dashboard/home_screen.dart';
import 'presentation/screens/pos/customer_display_screen.dart';
import 'presentation/theme/app_colors.dart';
import 'presentation/theme/app_theme.dart';

void main(List<String> args) async {
  // Anything that escapes onto the platform thread is written down too, so a
  // crash a moment after launch is not lost.
  PlatformDispatcher.instance.onError = (error, stack) {
    StartupLog.error('uncaught platform error', error, stack);
    return true;
  };

  WidgetsFlutterBinding.ensureInitialized();

  if (args.isNotEmpty && args.first == 'multi_window') {
    final windowId = args[1];
    // ignore: unused_local_variable
    final argument = args[2].isEmpty
        ? const {}
        : jsonDecode(args[2]) as Map<String, dynamic>;

    runApp(MaterialApp(
      debugShowCheckedModeBanner: false,
      home: CustomerDisplayScreen(windowId: windowId),
    ));
    return;
  }

  // The very first thing on a normal launch: start a log beside the app's data.
  // If the client PC refuses to open the app, this file (and .previous) tells us
  // exactly which step it reached - otherwise the failure is invisible, because
  // it happens before any window or screen exists.
  //
  // It deliberately stays below the customer-display branch: that window boots
  // a second engine in the same process, and letting it call begin() here
  // truncated the main window's log moments after login.
  // Ensure the unified portable folder tree (`POS_Data/database`, `images`,
  // `backups`, `logs`) exists beside the installed Windows executable.
  AppPaths.initialize();

  StartupLog.begin();
  StartupLog.info(
    'storage root: ${AppPaths.dataRoot.path} '
    '(portable: ${AppPaths.isPortable})',
  );

  // Initialize sqflite for Windows
  sqfliteFfiInit();

  // A blank or corrupt preferences file must never stop the POS from opening.
  // This runs before ANY preference is read: the Windows shared_preferences
  // implementation decodes the file with a bare json.decode, so a truncated
  // file (hard power cut / killed mid-write) makes SharedPreferences.getInstance()
  // throw before runApp — and the window never appears. A proved-bad file is
  // renamed aside and a clean one is recreated; a healthy file is untouched.
  try {
    await PreferencesRecovery.repairIfCorrupt().timeout(_startupStepTimeout);
    StartupLog.info('preferences ready');
  } catch (e, s) {
    StartupLog.error('preferences recovery failed (continuing)', e, s);
  }

  // Initialize ThemeProvider before the window opens, so the window is created
  // in the colour mode the user saved rather than flashing light first.
  try {
    await ThemeProvider().init().timeout(_startupStepTimeout);
    StartupLog.info('theme ready');
  } catch (e, s) {
    StartupLog.error('theme init failed (continuing)', e, s);
  }

  // Load the voice-welcome on/off choice before the UI so the first greeting
  // already respects it.
  try {
    await VoiceGreetingProvider().init().timeout(_startupStepTimeout);
    StartupLog.info('voice preference ready');
  } catch (e, s) {
    StartupLog.error('voice greeting init failed (continuing)', e, s);
  }

  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    try {
      await windowManager
          .ensureInitialized()
          .timeout(const Duration(seconds: 10));

      // Intercept the window close so a short farewell can be spoken first.
      // _closeGreeter always ends in destroy(), so the window can never be left
      // stuck open, even if the speech engine fails or hangs. A failure here
      // must not stop the window itself from being shown.
      windowManager.addListener(_closeGreeter);
      try {
        await windowManager
            .setPreventClose(true)
            .timeout(const Duration(seconds: 10));
      } catch (e, s) {
        StartupLog.error('close interception unavailable (continuing)', e, s);
      }

      final windowOptions = WindowOptions(
        center: true,
        title: 'New Shop POS',
        size: Size(1366, 860),
        minimumSize: Size(1024, 680),
        backgroundColor: ThemeProvider().isDarkMode
            ? AppColors.dark.canvas
            : AppColors.light.canvas,
        skipTaskbar: false,
        titleBarStyle: TitleBarStyle.normal,
      );
      windowManager.waitUntilReadyToShow(windowOptions, () async {
        try {
          await windowManager.show();
          await windowManager.focus();
          StartupLog.info('window shown');
          // Always open the POS in fullscreen for consistent layout.
          await Future<void>.delayed(const Duration(milliseconds: 350));
          await windowManager.setFullScreen(true);
        } catch (e, s) {
          StartupLog.error('window show failed', e, s);
        }
      });
    } catch (e, s) {
      // The window could not be created or shown. Fall through to runApp so the
      // app still has a chance to draw its own window rather than dying.
      StartupLog.error('window setup failed (continuing to runApp)', e, s);
    }
  }

  StartupLog.info('starting UI');
  runApp(const NewShopPOS());

  // Proves the UI actually painted. If a freeze report arrives with no
  // "first frame rendered" line, the stall is before/while drawing, not in a
  // later screen's data load.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    StartupLog.info('first frame rendered');
  });

  // Everything below is housekeeping the first frame does not need, so it
  // starts AFTER the UI is up. The launch snapshot (VACUUM INTO) and the cloud
  // setup get slower as the shop's database grows; awaiting them before runApp
  // would hold a blank window on screen at every start.
  unawaited(_initializeBackgroundServices());
}

/// No pre-window startup step may hold the shop on a blank screen for longer
/// than this. A platform call that never answers is logged and skipped rather
/// than freezing the app before `runApp`.
const Duration _startupStepTimeout = Duration(seconds: 5);

/// Starts the backup system and the phone-app cloud sync after launch.
///
/// The backup system writes a full database snapshot and may run a scheduled
/// backup; the cloud sync loads credentials and arms timers. Neither is needed
/// to show the UI, so both run off the critical startup path and are
/// best-effort — a failure must never stop the POS from opening.
///
/// The whole backup bootstrap is also **delayed** a short moment after launch.
/// It shares the database file with the login screen, and on the first open of
/// a new day it can run its heavy once-a-day pass; starting it immediately made
/// that pass compete with the first login for the file, which is what left the
/// login screen frozen. A few seconds of quiet first means the operator can
/// always log in.
Future<void> _initializeBackgroundServices() async {
  // Let the first screen and the first login have the database to themselves.
  await Future<void>.delayed(const Duration(seconds: 8));

  try {
    StartupLog.info('backup system starting');
    final settings = await DatabaseService()
        .getShopSettings()
        .timeout(const Duration(seconds: 15));
    final dbPath = await DatabaseService()
        .getDatabasePath()
        .timeout(const Duration(seconds: 15));
    await BackupService()
        .initializeBackupSystem(dbPath, settings: settings)
        .timeout(const Duration(minutes: 2));
    StartupLog.info('backup system ready');
  } catch (e, s) {
    StartupLog.error('backup system init failed (ignored)', e, s);
  }

  // Cloud sync to the New Shop POS phone app (no-op until configured)
  try {
    await SupabaseSyncService.instance.init().timeout(
          const Duration(seconds: 30),
        );
    StartupLog.info('cloud sync ready');
  } catch (e, s) {
    StartupLog.error('cloud sync init failed (ignored)', e, s);
  }
}

/// Speaks a short farewell when the shop is closed, then closes for real.
///
/// The close is intercepted (via `setPreventClose`) only so the farewell can
/// play. [onWindowClose] always finishes with `destroy()`, even if speech fails
/// or hangs, so the window can never get stuck open.
class _CloseGreeter with WindowListener {
  bool _closing = false;

  @override
  Future<void> onWindowClose() async {
    if (_closing) return;
    _closing = true;
    try {
      await VoiceGreetingProvider()
          .sayAndWait('Thank you for using the system.')
          .timeout(const Duration(seconds: 4));
    } catch (_) {
      // Never let a speech problem block the close.
    } finally {
      try {
        await windowManager.destroy();
      } catch (_) {
        // Nothing more can be done here; destroy is best-effort.
      }
    }
  }
}

final _CloseGreeter _closeGreeter = _CloseGreeter();

class NewShopPOS extends StatelessWidget {
  const NewShopPOS({super.key});

  @override
  Widget build(BuildContext context) => MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => ThemeProvider()),
          ChangeNotifierProvider(create: (_) => VoiceGreetingProvider()),
          ChangeNotifierProvider(create: (_) => AuthProvider()),
          ChangeNotifierProvider(create: (_) => CategoryProvider()),
          ChangeNotifierProvider(create: (_) => ProductProvider()),
          ChangeNotifierProvider(create: (_) => SalesProvider()),
          ChangeNotifierProvider(create: (_) => SettingsProvider()),
          ChangeNotifierProvider(create: (_) => ReportsProvider()),
          ChangeNotifierProvider(create: (_) => ProfitLossProvider()),
          ChangeNotifierProvider(create: (_) => ActivityLogProvider()),
          ChangeNotifierProvider(create: (_) => CustomerProvider()),
          ChangeNotifierProvider(create: (_) => SupplierProvider()),
          ChangeNotifierProvider(create: (_) => BatchProvider()),
          ChangeNotifierProvider(create: (_) => RefundReturnProvider()),
          ChangeNotifierProvider(create: (_) => PaymentProvider()),
          ChangeNotifierProvider(create: (_) => PurchaseOrderProvider()),
          ChangeNotifierProvider(create: (_) => ExpenseProvider()),
          ChangeNotifierProvider(create: (_) => GrnProvider()),
          ChangeNotifierProvider(create: (_) => WastageProvider()),
          ChangeNotifierProvider(create: (_) => ReloadCardProvider()),
          ChangeNotifierProvider(create: (_) => RepackProvider()),
          ChangeNotifierProvider(create: (_) => NetworkProvider()..init()),
        ],
        child: Consumer<ThemeProvider>(
          builder: (context, themeProvider, child) => MaterialApp(
            title: 'New Shop POS',
            // AppTheme.of() only ADDS the Inter family + the AppColors /
            // AppTypography theme extensions on top of the existing theme, so
            // every current screen keeps its exact colours, radii and spacing.
            theme: AppTheme.of(themeProvider.lightTheme),
            darkTheme: AppTheme.of(themeProvider.darkTheme),
            themeMode:
                themeProvider.isDarkMode ? ThemeMode.dark : ThemeMode.light,
            debugShowCheckedModeBanner: false,
            home: const _AuthGate(),
            routes: {
              '/login': (_) => const LoginScreen(),
              '/home': (_) => const HomeScreen(),
            },
          ),
        ),
      );
}

class _AuthGate extends StatelessWidget {
  const _AuthGate();

  @override
  Widget build(BuildContext context) => Consumer<AuthProvider>(
        builder: (context, authProvider, child) {
          if (authProvider.isLoggedIn) {
            return const HomeScreen();
          }
          // Always show the login screen. On fresh installs a default
          // admin account (admin / 801021) is seeded in the database.
          return const LoginScreen();
        },
      );
}
