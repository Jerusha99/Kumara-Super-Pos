import 'dart:async';
import 'dart:convert';
// `Size` collides between dart:ffi and dart:ui; this window only needs the
// dart:ui one, and dart:ffi just for `nullptr`.
import 'dart:ffi' hide Size;
import 'dart:io';
import 'dart:math' as math;
import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:win32/win32.dart';
import '../../../data/services/display_service.dart';
import '../../theme/app_colors.dart';
import '../../widgets/custom_widgets.dart';

/// The customer-facing screen that runs in its own window.
///
/// It shows the live cart and totals, and while the counter is idle it relaxes
/// into a branded welcome with a rotating promo and a gentle field of rising
/// bubbles. All of that is decorative: it is painted, deterministic and
/// self-contained, so it can never alter the layout, the totals or the window
/// placement logic below.
class CustomerDisplayScreen extends StatefulWidget {
  final String windowId;
  const CustomerDisplayScreen({super.key, required this.windowId});

  @override
  State<CustomerDisplayScreen> createState() => _CustomerDisplayScreenState();
}

class _CustomerDisplayScreenState extends State<CustomerDisplayScreen> {
  List<dynamic> _cartItems = [];
  double _total = 0.0;
  double _subtotal = 0.0;
  double _discount = 0.0;
  String _status = 'Welcome to Randil Grocery!';

  /// Refreshed by the idle ticker so the on-screen clock stays current without
  /// needing a second timer.
  DateTime _now = DateTime.now();

  // Idle promo slideshow (only while the cart is empty)
  Timer? _promoTimer;
  int _promoIndex = 0;
  // Keeps the window glued to the customer screen once placed.
  Timer? _reassertTimer;
  bool _placedOnTarget = false;

  /// Idle slides. Deliberately generic: the shop sells packaged groceries,
  /// household goods and phone reloads, so nothing here promises fresh produce
  /// or staple grains the shop does not actually stock.
  static const _promos = [
    (
      icon: Icons.storefront,
      title: 'Welcome to Randil Grocery',
      sub: 'Your trusted neighbourhood store',
    ),
    (
      icon: Icons.local_offer,
      title: 'Best prices in town',
      sub: 'Everyday essentials at fair prices',
    ),
    (
      icon: Icons.smartphone,
      title: 'Mobile reloads at the counter',
      sub: 'Top up your phone while you shop',
    ),
    (
      icon: Icons.verified,
      title: 'Quality you can count on',
      sub: 'Carefully stocked, honestly priced',
    ),
    (
      icon: Icons.volunteer_activism,
      title: 'Thank you for shopping with us',
      sub: 'We are glad to serve you today',
    ),
  ];

  @override
  void initState() {
    super.initState();

    // Listen for messages from the main window using the new API
    const channel = WindowMethodChannel(
      'pos_channel',
      mode: ChannelMode.unidirectional,
    );
    channel.setMethodCallHandler((call) async {
      if (call.method == 'updateCart') {
        try {
          final data = jsonDecode(call.arguments as String);
          setState(() {
            _cartItems = data['items'] as List<dynamic>;
            _total = (data['total'] as num).toDouble();
            _subtotal = (data['subtotal'] as num).toDouble();
            _discount = (data['discount'] as num).toDouble();
            _status = _cartItems.isEmpty
                ? 'Welcome to Randil Grocery!'
                : 'Please review your items';
          });
        } catch (e) {
          // Ignore malformed update and keep current state
        }
        return 'Success';
      }
      if (call.method == 'reconfigure') {
        // Main window wants us to (re)place ourselves on the customer screen.
        unawaited(_configureWindow());
        return 'Success';
      }
      return null;
    });

    // Fill the secondary display (falls back to the primary when no second
    // screen is attached) once the first frame has been rendered.
    WidgetsBinding.instance.addPostFrameCallback((_) => _configureWindow());

    // Idle ticker: keeps the clock current and rotates the promo cards.
    _promoTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      if (!mounted) return;
      setState(() {
        _now = DateTime.now();
        if (_cartItems.isEmpty) {
          _promoIndex = (_promoIndex + 1) % _promos.length;
        }
      });
    });
  }

  @override
  void dispose() {
    _promoTimer?.cancel();
    _reassertTimer?.cancel();
    super.dispose();
  }

  /// Finds this window's native handle. The desktop_multi_window plugin
  /// registers its windows under a dedicated Win32 class name, which makes it
  /// unambiguous from the main application window.
  int _findOwnWindow() {
    final className = 'FLUTTER_MULTI_WINDOW_WIN32_WINDOW'.toNativeUtf16();
    try {
      return FindWindow(className, nullptr);
    } finally {
      calloc.free(className);
    }
  }

  /// Moves the customer window onto the secondary monitor and expands it to a
  /// true borderless fullscreen.
  ///
  /// Dual-screen POS boxes can deliver WM_DPICHANGED and show-order surprises
  /// while a window hops monitors, so placement is retried until it verifiably
  /// sits on the target screen, then re-asserted periodically so nothing can
  /// drag it back to the main display.
  Future<void> _configureWindow() async {
    if (!Platform.isWindows) return;

    for (var attempt = 0; attempt < 15; attempt++) {
      if (await _placeOnTargetMonitor()) {
        _placedOnTarget = true;
        _startReassertTimer();
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    // No second screen detected yet (single monitor or slow driver init).
    // Keep checking so we place it when/if a second screen appears, but never
    // cover the cashier's primary screen.
    debugPrint('CustomerDisplay: no second screen yet; will keep checking');
    _startReassertTimer();
  }

  /// Single placement attempt: styles the window, hops it to the target
  /// monitor and verifies it actually landed there.
  Future<bool> _placeOnTargetMonitor() async {
    try {
      // Only force-fullscreen onto a real second screen. On a single-monitor
      // setup, covering the cashier screen makes the POS unusable.
      final target = DisplayService.secondary();
      if (target == null) return false;

      final handle = _findOwnWindow();
      if (handle == 0) return false;

      // Keep the customer screen out of the taskbar / alt-tab list.
      final exStyle = GetWindowLongPtr(handle, GWL_EXSTYLE);
      SetWindowLongPtr(
        handle,
        GWL_EXSTYLE,
        (exStyle | WS_EX_TOOLWINDOW) & 0xFFFFFFFF,
      );

      // Remove the title bar / border so the client area is the whole window.
      final style = GetWindowLongPtr(handle, GWL_STYLE);
      SetWindowLongPtr(
        handle,
        GWL_STYLE,
        ((style & ~WS_OVERLAPPEDWINDOW) | WS_POPUP) & 0xFFFFFFFF,
      );

      // Step 1: relocate (keep size) and let any WM_DPICHANGED settle.
      SetWindowPos(
        handle,
        HWND_TOP,
        target.left,
        target.top,
        0,
        0,
        SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // Step 2: fill the target monitor's physical bounds.
      SetWindowPos(
        handle,
        HWND_TOP,
        target.left,
        target.top,
        target.width,
        target.height,
        SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
      );

      // Verify — Windows may have nudged the window after us.
      final rect = calloc<RECT>();
      try {
        if (GetWindowRect(handle, rect) == 0) return false;
        final r = rect.ref;
        return (r.left - target.left).abs() <= 8 &&
            (r.top - target.top).abs() <= 8 &&
            ((r.right - r.left) - target.width).abs() <= 8 &&
            ((r.bottom - r.top) - target.height).abs() <= 8;
      } finally {
        calloc.free(rect);
      }
    } catch (e) {
      debugPrint('CustomerDisplay: window placement attempt failed: $e');
      return false;
    }
  }

  /// Keeps the window glued to the customer screen. Also keeps looking for a
  /// secondary screen so a late-detected monitor (driver/boot timing) is used.
  void _startReassertTimer() {
    if (_reassertTimer != null) return;
    _reassertTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (mounted) {
        unawaited(_reassertPlacement());
      }
    });
  }

  Future<void> _reassertPlacement() async {
    try {
      final secondary = DisplayService.secondary();
      // No second screen: don't cover the cashier screen. Keep checking so a
      // late-detected monitor is picked up.
      if (secondary == null) {
        _placedOnTarget = false;
        return;
      }
      if (!_placedOnTarget) {
        if (await _placeOnTargetMonitor()) {
          _placedOnTarget = true;
        }
        return;
      }

      final target = secondary;
      final handle = _findOwnWindow();
      if (handle == 0) return;

      final rect = calloc<RECT>();
      try {
        if (GetWindowRect(handle, rect) == 0) return;
        final r = rect.ref;
        final onTarget = (r.left - target.left).abs() <= 8 &&
            (r.top - target.top).abs() <= 8 &&
            ((r.right - r.left) - target.width).abs() <= 8 &&
            ((r.bottom - r.top) - target.height).abs() <= 8;
        if (onTarget) return;
      } finally {
        calloc.free(rect);
      }
      debugPrint('CustomerDisplay: window drifted — re-placing on screen 2');
      await _placeOnTargetMonitor();
    } catch (_) {
      // Best-effort only.
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return LayoutBuilder(
      builder: (context, constraints) {
        // Keep the layout readable from small kiosk screens up to 4K panels.
        final scale = (constraints.maxHeight / 1080).clamp(0.85, 1.8);
        final panelWidth =
            (constraints.maxWidth * 0.34).clamp(360.0, 760.0).toDouble();
        return MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
          ),
          child: Scaffold(
            backgroundColor: colors.canvas,
            body: Stack(
              fit: StackFit.expand,
              children: [
                // Decorative backdrop: a soft brand wash with rising bubbles.
                const Positioned.fill(child: _BackdropWash()),
                Positioned.fill(
                  child: _BubbleField(color: colors.primary, opacity: 0.16),
                ),
                Row(
                  // Stretch so the green brand panel always fills the height,
                  // whatever the monitor's aspect ratio is.
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Left side: item list or welcome
                    Expanded(
                      flex: 2,
                      child: Padding(
                        padding: const EdgeInsets.all(28),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildHeader(colors),
                            const SizedBox(height: 22),
                            Expanded(
                              child: _cartItems.isEmpty
                                  ? _buildWelcomeView(colors)
                                  : _buildCartListView(colors),
                            ),
                          ],
                        ),
                      ),
                    ),
                    // Right side: totals and branding
                    _buildBrandPanel(colors, panelWidth),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader(AppColors colors) {
    final count = _cartItems.length;
    return Row(
      children: [
        Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: colors.border),
            boxShadow: colors.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Image.asset(
            'assets/images/randil_logo.png',
            fit: BoxFit.cover,
          ),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Shopping Cart',
                style: TextStyle(
                  fontSize: 30,
                  fontWeight: FontWeight.w800,
                  color: colors.primary,
                  letterSpacing: -0.5,
                ),
              ),
              Text(
                'Randil Grocery · ${_dateLabel(_now)}',
                style: TextStyle(fontSize: 14, color: colors.textSecondary),
              ),
            ],
          ),
        ),
        _clockPill(colors),
        if (count > 0) ...[
          const SizedBox(width: 12),
          _countPill(colors, count),
        ],
      ],
    );
  }

  Widget _clockPill(AppColors colors) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: BorderRadius.circular(30),
          border: Border.all(color: colors.border),
          boxShadow: colors.cardShadow,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.schedule, size: 18, color: colors.primary),
            const SizedBox(width: 8),
            Text(
              _timeLabel(_now),
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w800,
                color: colors.textPrimary,
              ),
            ),
          ],
        ),
      );

  Widget _countPill(AppColors colors, int count) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: colors.primarySoft,
          borderRadius: BorderRadius.circular(30),
          border: Border.all(color: colors.primary.withOpacity(0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.shopping_basket_outlined,
              size: 18,
              color: colors.primary,
            ),
            const SizedBox(width: 8),
            Text(
              '$count item${count == 1 ? '' : 's'}',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: colors.onPrimarySoft,
              ),
            ),
          ],
        ),
      );

  Widget _buildWelcomeView(AppColors colors) {
    final promo = _promos[_promoIndex];
    return Center(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 120,
              height: 120,
              decoration: BoxDecoration(
                color: colors.surface,
                borderRadius: BorderRadius.circular(28),
                border: Border.all(color: colors.border),
                boxShadow: colors.cardShadowHover,
              ),
              clipBehavior: Clip.antiAlias,
              child: Image.asset(
                'assets/images/randil_logo.png',
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(height: 26),
            Text(
              'Welcome to Randil Grocery!',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 34,
                color: colors.primary,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.5,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              'Your order will appear here as it is scanned',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 18, color: colors.textTertiary),
            ),
            const SizedBox(height: 34),
            // Rotating promo card — crossfades every few seconds while idle.
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 700),
              transitionBuilder: (child, anim) => FadeTransition(
                opacity: anim,
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(0, 0.25),
                    end: Offset.zero,
                  ).animate(CurvedAnimation(
                      parent: anim, curve: Curves.easeOutCubic)),
                  child: child,
                ),
              ),
              child: _PromoCard(
                key: ValueKey(_promoIndex),
                icon: promo.icon,
                title: promo.title,
                sub: promo.sub,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCartListView(AppColors colors) {
    return ListView.builder(
      padding: EdgeInsets.zero,
      itemCount: _cartItems.length,
      itemBuilder: (context, index) {
        final item = _cartItems[index];
        // Newest item slides in; existing rows stay put.
        final isNew = index == _cartItems.length - 1;
        final card = _cartRow(colors, item);
        if (!isNew) return card;
        return TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: 1),
          duration: const Duration(milliseconds: 400),
          curve: Curves.easeOutCubic,
          builder: (context, t, child) => Opacity(
            opacity: t,
            child: Transform.translate(
              offset: Offset(24 * (1 - t), 0),
              child: Transform.scale(
                scale: 0.96 + 0.04 * t,
                child: child,
              ),
            ),
          ),
          child: card,
        );
      },
    );
  }

  Widget _cartRow(AppColors colors, dynamic item) {
    final qty = item['quantity'] as num;
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.border),
        boxShadow: colors.cardShadow,
      ),
      child: Row(
        children: [
          Container(
            constraints: const BoxConstraints(minWidth: 46),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: colors.primarySoft,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              '${fmtQty(qty)}×',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: colors.onPrimarySoft,
              ),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item['name']?.toString() ?? '',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Rs. ${(item['price'] as num).toStringAsFixed(2)} each',
                  style: TextStyle(fontSize: 15, color: colors.textSecondary),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Text(
            'Rs. ${(item['total'] as num).toStringAsFixed(2)}',
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w900,
              color: colors.primary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBrandPanel(AppColors colors, double width) {
    return Container(
      width: width,
      decoration: const BoxDecoration(
        // A deep brand-green gradient so the white type reads clearly,
        // whatever the app's light / dark setting is.
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF00843D), Color(0xFF00512A)],
        ),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: _BubbleField(
              color: Colors.white,
              opacity: 0.12,
              count: 10,
              seed: 29,
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Column(
                  children: [
                    Container(
                      width: 96,
                      height: 96,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.25),
                            blurRadius: 18,
                            offset: const Offset(0, 8),
                          ),
                        ],
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Image.asset(
                        'assets/images/randil_logo.png',
                        fit: BoxFit.cover,
                      ),
                    ),
                    const SizedBox(height: 18),
                    const Text(
                      'RANDIL GROCERY',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                        letterSpacing: 2,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'Your everyday grocery store',
                      style: TextStyle(fontSize: 13, color: Colors.white70),
                    ),
                  ],
                ),
                _buildTotalSection(colors),
                // A friendly cat that glances around on its own — there is no
                // cursor on a touch screen for its eyes to follow.
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const _CatEyes(size: 180),
                        const SizedBox(height: 8),
                        const Text(
                          'Hi there!',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Column(
                  children: [
                    Text(
                      _status,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 18,
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'Thank you for shopping with us',
                      style: TextStyle(fontSize: 13, color: Colors.white70),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTotalSection(AppColors colors) {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.12),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white24),
      ),
      child: Column(
        children: [
          _summaryRow('Items', '${_cartItems.length}'),
          const SizedBox(height: 6),
          _summaryRow('Subtotal', 'Rs. ${_subtotal.toStringAsFixed(2)}'),
          if (_discount > 0) ...[
            const SizedBox(height: 6),
            _summaryRow('Discount', '- Rs. ${_discount.toStringAsFixed(2)}'),
          ],
          const Divider(color: Colors.white24, height: 30),
          const Text(
            'TOTAL AMOUNT',
            style: TextStyle(
              fontSize: 16,
              color: Colors.white70,
              fontWeight: FontWeight.bold,
              letterSpacing: 1.5,
            ),
          ),
          const SizedBox(height: 8),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: _total),
              duration: const Duration(milliseconds: 600),
              curve: Curves.easeOutCubic,
              builder: (context, v, _) => Text(
                'Rs. ${v.toStringAsFixed(2)}',
                style: const TextStyle(
                  fontSize: 48,
                  fontWeight: FontWeight.w900,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _summaryRow(String label, String value) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: const TextStyle(fontSize: 17, color: Colors.white70),
        ),
        Text(
          value,
          style: const TextStyle(
            fontSize: 17,
            color: Colors.white,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }

  String _timeLabel(DateTime d) {
    final h12 = d.hour % 12 == 0 ? 12 : d.hour % 12;
    final mm = d.minute.toString().padLeft(2, '0');
    final ampm = d.hour < 12 ? 'AM' : 'PM';
    return '$h12:$mm $ampm';
  }

  String _dateLabel(DateTime d) {
    const weekdays = [
      'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun',
    ];
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${weekdays[d.weekday - 1]}, ${d.day} ${months[d.month - 1]}';
  }
}

/// A soft brand wash behind the customer screen — light at the top-left and
/// fading to the plain canvas, so the bubbles read without hurting contrast.
class _BackdropWash extends StatelessWidget {
  const _BackdropWash();

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            colors.primarySoft.withOpacity(0.6),
            colors.canvas,
            colors.canvas,
          ],
          stops: const [0, 0.45, 1],
        ),
      ),
    );
  }
}

/// One rotating idle promo slide on the customer-facing display.
class _PromoCard extends StatelessWidget {
  const _PromoCard({
    required this.icon,
    required this.title,
    required this.sub,
    super.key,
  });

  final IconData icon;
  final String title;
  final String sub;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Container(
      constraints: const BoxConstraints(maxWidth: 480),
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 22),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: colors.primary.withOpacity(0.25),
        ),
        boxShadow: [
          BoxShadow(
            color: colors.primary.withOpacity(0.12),
            blurRadius: 20,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 58,
            height: 58,
            decoration: BoxDecoration(
              color: colors.primarySoft,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: colors.primary, size: 30),
          ),
          const SizedBox(width: 18),
          Flexible(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w800,
                    color: colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  sub,
                  style: TextStyle(fontSize: 14, color: colors.textSecondary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A decorative field of translucent bubbles that slowly rise and drift.
///
/// Self-contained and deterministic: the controller lives here, positions come
/// from a tiny integer hash (not `Random`), so the bubbles never change between
/// frames or rebuilds. It ignores pointers and paints into its own layer, so it
/// cannot intercept taps or force the rest of the screen to repaint.
class _BubbleField extends StatefulWidget {
  const _BubbleField({
    required this.color,
    this.opacity = 0.16,
    this.count = 14,
    this.seed = 11,
  });

  /// One full rise cycle. Slow, so the motion stays calm and unobtrusive.
  static const Duration cycle = Duration(seconds: 18);

  final Color color;
  final double opacity;
  final int count;
  final int seed;

  @override
  State<_BubbleField> createState() => _BubbleFieldState();
}

class _BubbleFieldState extends State<_BubbleField>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: _BubbleField.cycle)
      ..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: RepaintBoundary(
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, _) => CustomPaint(
              painter: _BubblePainter(
                progress: _controller.value,
                color: widget.color,
                opacity: widget.opacity,
                count: widget.count,
                seed: widget.seed,
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      );
}

class _BubblePainter extends CustomPainter {
  _BubblePainter({
    required this.progress,
    required this.color,
    required this.opacity,
    required this.count,
    required this.seed,
  });

  final double progress;
  final Color color;
  final double opacity;
  final int count;
  final int seed;

  /// Deterministic pseudo-random in [0, 1). A small integer hash keeps the
  /// bubbles in exactly the same place on every repaint.
  double _rand(int i, int salt) {
    final h = ((i + 1) * 73856093) ^
        ((salt + 1) * 19349663) ^
        ((seed + 1) * 83492791);
    return ((h & 0x7fffffff) % 10000) / 10000.0;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final shortest = size.shortestSide;
    for (var i = 0; i < count; i++) {
      final rFrac = _rand(i, 1);
      final xFrac = _rand(i, 2);
      final drift = _rand(i, 3);
      final speed = 0.35 + _rand(i, 4) * 0.75;
      final phase = _rand(i, 5);

      final radius = shortest * (0.02 + rFrac * 0.06);

      // Travel from below the bottom edge to above the top edge, looping.
      final travel = (phase + progress * speed) % 1.0;
      final y = size.height * (1.15 - travel * 1.3);
      final wobble = math.sin((travel + phase) * math.pi * 2) *
          size.width *
          0.02 *
          drift;
      final x = size.width * (0.05 + xFrac * 0.9) + wobble;

      // Fade in at the bottom and out at the top so bubbles never pop.
      final envelope = math.sin(travel * math.pi);
      final alpha = (opacity * envelope).clamp(0.0, 1.0);
      if (alpha <= 0.002) continue;

      final center = Offset(x, y);
      canvas.drawCircle(
        center,
        radius,
        Paint()..color = color.withOpacity(alpha),
      );
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..color = color.withOpacity((alpha * 0.6).clamp(0.0, 1.0))
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _BubblePainter old) =>
      old.progress != progress ||
      old.color != color ||
      old.opacity != opacity ||
      old.count != count ||
      old.seed != seed;
}

/// A friendly cat that keeps an eye on the counter.
///
/// The shop runs on touch screens, so there is no cursor for the gaze to
/// follow. Instead the cat looks left, right, up and down on a twelve-second
/// loop — dwelling on each glance — and blinks, breathes and flicks its tail
/// along the way. The whole cat is one [CustomPainter] driven by a single
/// timing value: no asset, no animation package, and crisp at any size.
class _CatEyes extends StatefulWidget {
  const _CatEyes({required this.size});

  final double size;

  @override
  State<_CatEyes> createState() => _CatEyesState();
}

class _CatEyesState extends State<_CatEyes>
    with SingleTickerProviderStateMixin {
  // One twelve-second loop drives everything: gaze, blink, tail, breathing.
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 12),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: SizedBox(
          width: widget.size,
          height: widget.size,
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, _) => CustomPaint(
              painter: _CatPainter(_controller.value * 12),
            ),
          ),
        ),
      );
}

class _CatPainter extends CustomPainter {
  _CatPainter(this.t);

  /// Seconds into the twelve-second loop (0..12).
  final double t;

  // Gaze keyframes: [time, x, y], where x and y run -1..1.
  // Centre -> left -> right -> up -> down -> centre, pausing on each glance.
  static const _keyframes = <List<double>>[
    [0, 0, 0], [1.5, 0, 0],
    [2.5, -1, 0], [4, -1, 0],
    [5, 1, 0], [6.5, 1, 0],
    [7.5, 0, -1], [8.5, 0, -1],
    [9.5, 0, 1], [10.5, 0, 1],
    [11.5, 0, 0], [12, 0, 0],
  ];

  static const _orange = Color(0xFFF2994A);
  static const _dark = Color(0xFFD9772B);
  static const _cream = Color(0xFFFFE8CC);
  static const _pink = Color(0xFFFFA6B8);
  static const _ink = Color(0xFF3A2418);

  Offset _gaze() {
    for (var i = 0; i < _keyframes.length - 1; i++) {
      if (t <= _keyframes[i + 1][0]) {
        final span = _keyframes[i + 1][0] - _keyframes[i][0];
        final f = span == 0 ? 1.0 : (t - _keyframes[i][0]) / span;
        final e = Curves.easeInOutCubic.transform(f.clamp(0.0, 1.0));
        return Offset(
          _keyframes[i][1] + (_keyframes[i + 1][1] - _keyframes[i][1]) * e,
          _keyframes[i][2] + (_keyframes[i + 1][2] - _keyframes[i][2]) * e,
        );
      }
    }
    return Offset.zero;
  }

  double _blink() {
    var blink = 0.0;
    for (final start in const [1.0, 5.2, 9.0, 11.2]) {
      final d = t - start;
      if (d > 0 && d < 0.28) {
        blink = math.max(blink, math.sin(math.pi * d / 0.28));
      }
    }
    return blink;
  }

  Paint _fill(Color color) => Paint()..color = color;

  Paint _stroke(Color color, double width) => Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    // The cat is drawn in a 400x400 space. Scale it to fit and nudge it up a
    // little so the tail, which reaches just past 400 while wagging, and the
    // glow stay comfortably inside the box.
    canvas.save();
    canvas.scale(size.shortestSide / 420);
    canvas.translate(0, -12.5);

    final breathe = math.sin(math.pi * t) * 3;
    final wag = math.sin(2 * math.pi * t / 3) * 22;
    final gaze = _gaze();
    final blink = _blink();

    // Soft glow behind the cat.
    canvas.drawCircle(
      const Offset(200, 220),
      190,
      Paint()
        ..shader = const RadialGradient(
          colors: [Color(0x33FFD9A0), Color(0x00FFD9A0)],
        ).createShader(
          Rect.fromCircle(center: const Offset(200, 220), radius: 190),
        ),
    );

    // Tail (wags).
    final tail = Path()
      ..moveTo(285, 345)
      ..cubicTo(360, 350 + wag * 0.3, 370 + wag, 270, 335 + wag * 1.4, 215);
    canvas.drawPath(tail, _stroke(_dark, 30));
    canvas.drawPath(tail, _stroke(_orange, 24));

    // Body, belly and paws.
    canvas.drawOval(
      Rect.fromCenter(
        center: const Offset(200, 335),
        width: 210 + breathe,
        height: 150 + breathe,
      ),
      _fill(_orange),
    );
    canvas.drawOval(
      Rect.fromCenter(
        center: const Offset(200, 350),
        width: 110 + breathe,
        height: 95,
      ),
      _fill(_cream),
    );
    for (final x in const [158.0, 242.0]) {
      final paw = Rect.fromCenter(center: Offset(x, 400), width: 56, height: 30);
      canvas.drawOval(paw, _fill(_cream));
      canvas.drawOval(paw, _stroke(_dark, 3));
    }

    // Ears.
    for (final mirror in const [false, true]) {
      double x(double v) => mirror ? 400 - v : v;
      final outer = Path()
        ..moveTo(x(98), 172)
        ..lineTo(x(108), 52)
        ..lineTo(x(182), 104)
        ..close();
      final inner = Path()
        ..moveTo(x(118), 150)
        ..lineTo(x(121), 86)
        ..lineTo(x(160), 112)
        ..close();
      canvas.drawPath(outer, _fill(_orange));
      canvas.drawPath(inner, _fill(_pink));
    }

    // Head.
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(200, 205), width: 250, height: 215),
      _fill(_orange),
    );

    // Forehead stripes.
    for (final p in const [
      [200.0, 118.0, 200.0, 150.0],
      [180.0, 124.0, 184.0, 146.0],
      [220.0, 124.0, 216.0, 146.0],
    ]) {
      canvas.drawLine(Offset(p[0], p[1]), Offset(p[2], p[3]), _stroke(_dark, 7));
    }

    // Cheeks and muzzle.
    canvas.drawCircle(
      const Offset(120, 245),
      17,
      _fill(const Color(0x66FF8FA3)),
    );
    canvas.drawCircle(
      const Offset(280, 245),
      17,
      _fill(const Color(0x66FF8FA3)),
    );
    canvas.drawOval(
      Rect.fromCenter(center: const Offset(200, 250), width: 92, height: 62),
      _fill(_cream),
    );

    // Eyes — the star of the show.
    _eye(canvas, const Offset(153, 195), gaze, blink);
    _eye(canvas, const Offset(247, 195), gaze, blink);

    // Nose and mouth.
    canvas.drawPath(
      Path()
        ..moveTo(190, 232)
        ..lineTo(210, 232)
        ..lineTo(200, 245)
        ..close(),
      _fill(_pink),
    );
    final mouth = Path()
      ..moveTo(200, 245)
      ..lineTo(200, 252)
      ..moveTo(200, 252)
      ..quadraticBezierTo(190, 266, 177, 257)
      ..moveTo(200, 252)
      ..quadraticBezierTo(210, 266, 223, 257);
    canvas.drawPath(mouth, _stroke(_ink, 3));

    // Whiskers, gently swaying.
    final sway = math.sin(2 * math.pi * t / 4) * 3;
    for (final side in const [-1.0, 1.0]) {
      for (final dy in const [-8.0, 4.0, 16.0]) {
        canvas.drawLine(
          Offset(200 + side * 40, 252 + dy * 0.4),
          Offset(200 + side * 112, 245 + dy + sway * (dy / 8)),
          _stroke(const Color(0xFFFFF4E6), 2),
        );
      }
    }

    canvas.restore();
  }

  /// One eye: a bright sclera, a green iris that follows [gaze], and a blink
  /// squash that closes it from the top.
  void _eye(Canvas canvas, Offset centre, Offset gaze, double blink) {
    final rect = Rect.fromCenter(center: centre, width: 64, height: 72);
    canvas.save();
    canvas.translate(centre.dx, centre.dy);
    canvas.scale(1, 1 - 0.95 * blink);
    canvas.translate(-centre.dx, -centre.dy);
    canvas.clipPath(Path()..addOval(rect));
    canvas.drawOval(rect, _fill(const Color(0xFFFDFDF2)));

    final iris = centre + Offset(gaze.dx * 12, gaze.dy * 15);
    canvas.drawCircle(
      iris,
      25,
      Paint()
        ..shader = const RadialGradient(
          colors: [Color(0xFFD4F27A), Color(0xFF3E9B3E)],
        ).createShader(Rect.fromCircle(center: iris, radius: 25)),
    );
    canvas.drawOval(
      Rect.fromCenter(center: iris, width: 11, height: 36),
      _fill(Colors.black),
    );
    canvas.drawCircle(iris + const Offset(-8, -10), 5.5, _fill(Colors.white));
    canvas.drawCircle(iris + const Offset(7, 9), 2.5, _fill(Colors.white70));
    canvas.drawOval(rect, _stroke(_ink, 7));
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _CatPainter old) => old.t != t;
}
