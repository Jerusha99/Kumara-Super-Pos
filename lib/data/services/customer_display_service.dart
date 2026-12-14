import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:window_manager/window_manager.dart';

import '../../presentation/providers/sales_provider.dart';

/// Owns the optional "Customer Display" window (second monitor) for the whole
/// app session.
///
/// The window is created ONCE when a user logs in and is kept alive for as
/// long as the app runs. It is never recreated, hidden or destroyed while
/// switching tabs, which keeps the main window responsive.
class CustomerDisplayService {
  CustomerDisplayService._();

  static final CustomerDisplayService instance = CustomerDisplayService._();

  WindowController? _window;
  SalesProvider? _salesProvider;
  bool _started = false;
  bool _hidden = false;
  Timer? _heartbeat;

  bool get isConnected => _window != null && !_hidden;

  /// Reason the customer window failed to open/show, for user-facing errors.
  String? lastError;

  /// Starts the service. Should be called exactly once after login.
  Future<void> start({required SalesProvider salesProvider}) async {
    if (_salesProvider == null) {
      _salesProvider = salesProvider;
      salesProvider.addListener(_pushCart);
    }
    if (_started) return;
    _started = true;
    try {
      await _openWindow().timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('CustomerDisplayService: start failed: $e');
      lastError = e.toString();
    }
    // The heartbeat is started in _openWindow once a real display exists (see
    // _ensureHeartbeat). If opening failed there is no point ticking a timer
    // for a window that is not there - that leaked a timer for the whole test
    // session and, in production, for the whole app run.
  }

  /// Starts the 2-second cart-push heartbeat if it is not already running.
  ///
  /// Called only after the customer display window has really opened, so no
  /// timer is left running when there is no window to push to.
  void _ensureHeartbeat() {
    _heartbeat ??= Timer.periodic(
      const Duration(seconds: 2),
      (_) => _pushCart(),
    );
  }

  /// Opens (or re-shows) the customer display window.
  Future<bool> reopen() async {
    await _openWindow();
    return _window != null;
  }

  /// Hides the customer display window (if it is open/visible).
  Future<void> close() async {
    final window = _window;
    if (window == null || _hidden) return;
    _hidden = true;
    try {
      await window.hide();
    } catch (e) {
      debugPrint('CustomerDisplayService: failed to hide window: $e');
      _hidden = false;
    }
  }

  /// Opens the display if hidden, hides it if showing. Returns the new
  /// visibility state (`true` = showing).
  Future<bool> toggle() async {
    if (_window != null && !_hidden) {
      await close();
      return false;
    }
    await _openWindow();
    return isConnected;
  }

  Future<void> _openWindow() async {
    if (!Platform.isWindows) return;

    if (_window == null) {
      try {
        // Always create a dedicated customer window. getAll() also returns the
        // main window, which must never be reused/hidden as the display.
        _window = await WindowController.create(
          const WindowConfiguration(arguments: ''),
        ).timeout(const Duration(seconds: 8));
      } catch (e) {
        debugPrint('CustomerDisplayService: failed to open window: $e');
        lastError = e.toString();
        _window = null;
        return;
      }
    }

    if (_hidden) {
      _hidden = false;
      try {
        await _window!.show().timeout(const Duration(seconds: 5));
        // Re-place the window on the customer monitor every time it is
        // re-shown (it may have been dragged or the displays re-arranged).
        unawaited(_requestReconfigure());
        _ensureHeartbeat();
      } catch (e) {
        debugPrint('CustomerDisplayService: failed to show window: $e');
      }
      return;
    }

    try {
      await _window!.show().timeout(const Duration(seconds: 5));

      // Ask the display window to place itself on the customer monitor; its
      // engine may boot a moment after show(), so retry briefly.
      unawaited(_requestReconfigure());

      // Opening the extra window can drop the main window out of fullscreen on
      // some Windows setups, so re-assert it now that the display exists.
      await _ensureMainFullScreen().timeout(const Duration(seconds: 4));
    } catch (e) {
      debugPrint('CustomerDisplayService: failed to show window: $e');
      lastError = e.toString();
      _window = null;
      return;
    }
    lastError = null;
    _ensureHeartbeat();

    // The sub-window registers its channel handler asynchronously; retry the
    // initial push for a short while.
    for (var attempt = 0; attempt < 5; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final ok = await _pushCart().timeout(
        const Duration(seconds: 2),
        onTimeout: () => false,
      );
      if (ok) break;
    }
  }

  /// Asks the customer display window to (re)place itself on the secondary
  /// monitor. The sub-window registers its handler asynchronously, so this
  /// retries for a short while.
  Future<void> _requestReconfigure() async {
    for (var attempt = 0; attempt < 8; attempt++) {
      try {
        const channel = WindowMethodChannel(
          'pos_channel',
          mode: ChannelMode.unidirectional,
        );
        await channel
            .invokeMethod('reconfigure', '')
            .timeout(const Duration(seconds: 2));
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
  }

  /// Keeps the cashier window filling the primary display.
  Future<void> _ensureMainFullScreen() async {
    try {
      await windowManager.ensureInitialized();
      final isFull = await windowManager.isFullScreen();
      if (!isFull) {
        await windowManager.setFullScreen(true);
      }
    } catch (e) {
      debugPrint('CustomerDisplayService: could not set fullscreen: $e');
    }
  }

  /// Pushes the current cart state to the customer display now.
  Future<bool> syncNow() => _pushCart();

  Future<bool> _pushCart() async {
    final window = _window;
    final provider = _salesProvider;
    if (window == null || _hidden || provider == null) return false;

    final cartData = {
      'items': provider.cartItems
          .map((item) => {
                'name': item.product.name,
                'quantity': item.quantity,
                'price': item.unitPrice,
                'total': item.total,
              })
          .toList(),
      'total': provider.total,
      'subtotal': provider.subtotal,
      'discount': provider.totalDiscount,
    };

    try {
      const channel = WindowMethodChannel(
        'pos_channel',
        mode: ChannelMode.unidirectional,
      );
      await channel
          .invokeMethod('updateCart', jsonEncode(cartData))
          .timeout(const Duration(seconds: 2));
      return true;
    } catch (e) {
      debugPrint('CustomerDisplayService: update push failed: $e');
      return false;
    }
  }
}