import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../core/utils/greeting.dart';
import '../../../data/models/user.dart';
import '../../../data/services/customer_display_service.dart';
import '../../providers/auth_provider.dart';
import '../../providers/category_provider.dart';
import '../../providers/customer_provider.dart';
import '../../providers/expense_provider.dart';
import '../../providers/grn_provider.dart';
import '../../providers/network_provider.dart';
import '../../providers/product_provider.dart';
import '../../providers/purchase_order_provider.dart';
import '../../providers/refund_return_provider.dart';
import '../../providers/reload_card_provider.dart';
import '../../providers/repack_provider.dart';
import '../../providers/reports_provider.dart';
import '../../providers/sales_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/supplier_provider.dart';
import '../../providers/voice_greeting_provider.dart';
import '../../providers/wastage_provider.dart';
import '../../shell/app_sidebar.dart';
import '../../shell/app_top_bar.dart';
import '../../shell/command_palette.dart';
import '../../components/confirm_dialog.dart';
import '../../theme/app_colors.dart';
import '../../widgets/custom_widgets.dart';
import '../admin/customer_management_screen.dart';
import '../admin/repack_screen.dart';
import '../dashboard/dashboard_screen.dart';
import '../inventory/batch_management_screen.dart';
import '../inventory/expiry_screen.dart';
import '../inventory/grn_screen.dart';
import '../inventory/inventory_screen.dart';
import '../inventory/purchase_order_screen.dart';
import '../inventory/shopping_bag_screen.dart';
import '../inventory/wastage_management_screen.dart';
import '../pos/pos_screen.dart';
import '../refunds/refund_return_screen.dart';
import '../reload_cards/reload_card_screen.dart';
import '../reports/activity_log_screen.dart';
import '../reports/bill_history_screen.dart';
import '../reports/day_sales_screen.dart';
import '../reports/expense_management_screen.dart';
import '../reports/reports_screen.dart';
import '../settings/settings_screen.dart';
import '../supplier/supplier_screen.dart';
import '../supplier/supplier_returns_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin {
  int _selectedIndex = 0;
  int _settingsInitialPane = 0;
  bool _sidebarCollapsed = false;
  late AnimationController _pageTransitionController;
  late Animation<double> _fadeAnimation;
  late Animation<Offset> _slideAnimation;
  late Future<void> _initFuture;

  /// True once the launch greeting has been queued, so it can only ever run
  /// once per HomeScreen (i.e. once per system opening).
  bool _greetingStarted = false;
  bool _greetingVisible = false;

  /// The floating greeting, held so it can be animated in/out and always
  /// removed again (even if the window closes mid-greeting).
  OverlayEntry? _greetingEntry;

  /// Drives the greeting's timings. Held so [dispose] can cancel it — a timer
  /// firing against a disposed state would be a crash waiting to happen.
  Timer? _greetingTimer;

  // Admin screens order.
  // These delegate to [AppSidebar], the single source of truth for the shell's
  // screens, so the labels, their icons and the sidebar's index-based groups
  // can never drift apart (a drift that once hid Settings from the sidebar).
  List<String> get _adminNavLabels => AppSidebar.adminLabels;
  List<IconData> get _adminNavIcons => AppSidebar.adminIcons;

  // Cashier screens
  List<String> get _cashierNavLabels => AppSidebar.cashierLabels;
  List<IconData> get _cashierNavIcons => AppSidebar.cashierIcons;

  @override
  void initState() {
    super.initState();
    _pageTransitionController = AnimationController(
      duration: const Duration(milliseconds: 400),
      vsync: this,
    );

    _fadeAnimation = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(parent: _pageTransitionController, curve: Curves.easeIn),
    );

    _slideAnimation =
        Tween<Offset>(begin: const Offset(0.2, 0), end: Offset.zero).animate(
      CurvedAnimation(
          parent: _pageTransitionController, curve: Curves.easeOutCubic),
    );

    _initFuture = _initializeData().timeout(
      // Watchdog: the shop must always reach a usable screen. If a local query
      // is pathologically slow (a huge database, a lock from a backup) we show
      // the shell anyway and let each screen load its own data, instead of
      // leaving the cashier staring at a spinner.
      const Duration(seconds: 25),
      onTimeout: () {
        debugPrint('HomeScreen: initial load exceeded 25s — showing the shell');
      },
    );

    // A fresh welcome every time the system is opened: it waits for the shell
    // to finish loading, floats in over it and hides itself, so it never needs
    // a click and can never block the cashier.
    unawaited(_runStartupGreeting());

    // Connect the cart listener without opening a second native window.
    // The cashier can open the optional customer display from the dashboard.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final salesProvider = context.read<SalesProvider>();
      CustomerDisplayService.instance.attachSalesProvider(salesProvider);
    });
  }

  @override
  void dispose() {
    _greetingTimer?.cancel();
    _greetingTimer = null;
    _removeGreetingEntry();
    _pageTransitionController.dispose();
    super.dispose();
  }

  void _removeGreetingEntry() {
    final entry = _greetingEntry;
    if (entry == null) return;
    _greetingEntry = null;
    try {
      entry.remove();
    } catch (_) {
      // The overlay can already be gone when the window is closing.
    }
  }

  /// Shows the time-appropriate welcome ("Good morning, Admin 👋") once per
  /// launch and then takes itself off the screen again.
  ///
  /// It waits for [_initFuture] so the banner never lands on top of the
  /// loading spinner, and every step after that runs off one cancelable
  /// [Timer] chain — closing the app mid-greeting simply stops it, so nothing
  /// can ever fire against a disposed state.
  Future<void> _runStartupGreeting() async {
    if (_greetingStarted) return;
    _greetingStarted = true;
    try {
      await _initFuture;
    } catch (_) {
      // The shell shows its own error state; the greeting still happens.
    }
    if (!mounted) return;
    _greetingTimer = Timer(const Duration(milliseconds: 450), _showGreeting);
  }

  /// Puts the banner on the overlay and starts it fading in.
  void _showGreeting() {
    if (!mounted) return;
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;

    // Speak the welcome (best-effort; toggleable in Settings → Appearance).
    _speakWelcome();

    _greetingEntry = OverlayEntry(builder: (_) => _buildGreetingBanner());
    overlay.insert(_greetingEntry!);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _greetingVisible = true);
      _greetingEntry?.markNeedsBuild();
    });

    _greetingTimer = Timer(const Duration(seconds: 4), _hideGreeting);
  }

  /// Starts the banner fading out, then takes it off the overlay once the
  /// fade has had time to finish.
  void _hideGreeting() {
    if (!mounted) return;
    setState(() => _greetingVisible = false);
    _greetingEntry?.markNeedsBuild();
    _greetingTimer =
        Timer(const Duration(milliseconds: 600), _removeGreetingEntry);
  }

  /// Launch greeting: sleek frosted-glass Dynamic Island that arrives like a
  /// falling water drop, shows a warm time-based + daily rotating message, and
  /// retracts cleanly away.
  Widget _buildGreetingBanner() {
    final colors = context.appColors;
    final user = context.read<AuthProvider>().currentUser;
    final shopName = context.read<SettingsProvider>().settings.shopName.trim();
    final now = DateTime.now();
    final greeting = greetingWithName(_displayName(user), hour: now.hour);
    final dailyNote = dailyGreetingSubtitle(now);
    final systemLabel = shopName.isEmpty ? 'Supermarket POS' : shopName;

    return IgnorePointer(
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.only(top: 12),
          child: AnimatedSlide(
            duration: const Duration(milliseconds: 520),
            curve: _greetingVisible ? Curves.easeOutBack : Curves.easeInBack,
            offset: _greetingVisible ? Offset.zero : const Offset(0, -1.6),
            child: AnimatedScale(
              duration: const Duration(milliseconds: 480),
              curve: _greetingVisible ? Curves.easeOutBack : Curves.easeInCubic,
              scale: _greetingVisible ? 1.0 : 0.35,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 340),
                curve: Curves.easeOut,
                opacity: _greetingVisible ? 1 : 0,
                child: Material(
                  color: Colors.transparent,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 480),
                        curve: Curves.easeOutCubic,
                        constraints: BoxConstraints(
                          minWidth: _greetingVisible ? 420 : 60,
                          maxWidth: 580,
                        ),
                        padding: EdgeInsets.symmetric(
                          horizontal: _greetingVisible ? 24 : 14,
                          vertical: 15,
                        ),
                        decoration: BoxDecoration(
                          color: (colors.isDark
                                  ? const Color(0xFF14241C)
                                  : Colors.white)
                              .withValues(alpha: colors.isDark ? 0.78 : 0.76),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: colors.primary.withValues(alpha: 0.38),
                            width: 1.4,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: colors.primary.withValues(alpha: 0.16),
                              blurRadius: 28,
                              offset: const Offset(0, 12),
                            ),
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.10),
                              blurRadius: 16,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // Glowing water-drop emerald indicator badge
                            Container(
                              width: 44,
                              height: 44,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                gradient: LinearGradient(
                                  colors: [
                                    colors.primary,
                                    const Color(0xFF34C76A),
                                  ],
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: colors.primary.withValues(alpha: 0.38),
                                    blurRadius: 12,
                                    offset: const Offset(0, 4),
                                  ),
                                ],
                              ),
                              child: const Icon(
                                Icons.water_drop_rounded,
                                color: Colors.white,
                                size: 22,
                              ),
                            ),
                            const SizedBox(width: 14),
                            Flexible(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '$greeting — Welcome to $systemLabel',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: colors.textPrimary,
                                      fontSize: 16,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: -0.2,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    dailyNote,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: colors.textSecondary,
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 16),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: colors.primarySoft,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '${now.day}/${now.month}/${now.year}',
                                style: TextStyle(
                                  color: colors.onPrimarySoft,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The signed-in person's real name, falling back to the username. Never a
  /// role label — the greeting should not call someone "Admin".
  String _displayName(User? user) {
    final full = user?.fullName.trim() ?? '';
    if (full.isNotEmpty) return full;
    return user?.username ?? '';
  }

  /// Speaks the same welcome the banner shows, when the voice welcome is on.
  /// Wrapped so a speech failure can never affect the greeting.
  void _speakWelcome() {
    try {
      final user = context.read<AuthProvider>().currentUser;
      final shop = context.read<SettingsProvider>().settings.shopName;
      final text = spokenWelcome(_displayName(user), shop);
      unawaited(context.read<VoiceGreetingProvider>().greet(text));
    } catch (_) {
      // Voice is a nicety; ignore any failure.
    }
  }

  String _headerDate(DateTime date) {
    const weekdays = [
      'Monday',
      'Tuesday',
      'Wednesday',
      'Thursday',
      'Friday',
      'Saturday',
      'Sunday'
    ];
    const months = [
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December'
    ];
    return '${weekdays[date.weekday - 1]}, ${date.day} '
        '${months[date.month - 1]} ${date.year}';
  }

  Future<void> _initializeData() async {
    final productProvider = context.read<ProductProvider>();
    final settingsProvider = context.read<SettingsProvider>();
    final customerProvider = context.read<CustomerProvider>();
    final reportProvider = context.read<ReportsProvider>();
    final categoryProvider = context.read<CategoryProvider>();

    // Yield OUT of the build/layout phase before any provider notifies: the
    // loaders call notifyListeners() synchronously when they start, and
    // notifying while the framework is mid-build throws "setState() called
    // during build" (blanked the home/dashboard on entry).
    await Future<void>.microtask(() {});

    // Reload the grid/selectors whenever the LAN catalog sync refreshes data.
    final networkProvider = context.read<NetworkProvider>();
    networkProvider.onCatalogSynced = () {
      if (!mounted) {
        return;
      }
      unawaited(productProvider.loadProducts());
      unawaited(customerProvider.loadCustomers());
      unawaited(context.read<CategoryProvider>().loadCategories());
      unawaited(context.read<SupplierProvider>().loadSuppliers());
      // The admin PC may have pushed a new label-scale layout with the catalog.
      unawaited(context.read<SettingsProvider>().loadSettings());
    };

    // A sale pushed in from another terminal: refresh stock + today's figures
    // so this machine always shows the real, current numbers.
    networkProvider.onRemoteSaleReceived = () {
      if (!mounted) {
        return;
      }
      unawaited(productProvider.loadProducts());
      unawaited(reportProvider.generateDailyReport(DateTime.now()));
      unawaited(context.read<RefundReturnProvider>().loadRefunds());
    };

    // Mirrored data landed from the other PC: the whole shop's day — bills,
    // expenses, wastage, reload cards, refunds, repacks, goods received and
    // supplier payments — must repaint without the user touching anything.
    networkProvider.onFinancialsSynced = () {
      if (!mounted) {
        return;
      }
      unawaited(reportProvider.generateDailyReport(DateTime.now()));
      _reloadMirroredData();
    };

    // These are independent local reads (products, categories, settings,
    // customers, today's report and refunds). Running them together instead of
    // one-after-another is what keeps the post-login spinner short; sqflite
    // serialises the queries underneath, so this is safe.
    await Future.wait([
      productProvider.loadProducts(),
      // Categories are what the POS category strip is built from, and they
      // belong right alongside the products they classify. They used to be
      // loaded ONLY by the LAN catalog sync above, so on a morning start — when
      // the sync has nothing new to hand over and stays quiet — the POS opened
      // with an empty category row, and the cashier had to visit Inventory and
      // come back before the categories appeared. Load them here, on every
      // start, regardless.
      categoryProvider.loadCategories(),
      settingsProvider.loadSettings(),
      customerProvider.loadCustomers(),
      reportProvider.generateDailyReport(DateTime.now()),
      context.read<RefundReturnProvider>().loadRefunds(),
    ]);
  }

  /// Reloads every screen-level list fed by the LAN mirror. These are cheap
  /// local queries, called whenever the other PC's records land.
  void _reloadMirroredData() {
    if (!mounted) {
      return;
    }
    unawaited(context.read<WastageProvider>().loadWastages());
    unawaited(context.read<ReloadCardProvider>().loadCards());
    unawaited(context.read<RepackProvider>().loadAll());
    unawaited(context.read<RefundReturnProvider>().loadRefunds());
    unawaited(context.read<ExpenseProvider>().loadExpenses());
    unawaited(context.read<GrnProvider>().loadNotes());
    unawaited(context.read<PurchaseOrderProvider>().loadOrders());
    unawaited(context.read<SupplierProvider>().loadSuppliers());
    unawaited(context.read<CustomerProvider>().loadCustomers());
    unawaited(context.read<ProductProvider>().loadProducts());
    // A new item pushed up from the office PC may also introduce a new
    // category, so the category selectors repaint with it too.
    unawaited(context.read<CategoryProvider>().loadCategories());
  }

  void _handleNavigation(int index) {
    final user = context.read<AuthProvider>().currentUser;
    final isAdmin = user?.role == UserRole.admin;
    final maxIndex =
        (isAdmin ? _adminNavLabels.length : _cashierNavLabels.length) - 1;
    final nextIndex = index.clamp(0, maxIndex);

    _pageTransitionController.forward(from: 0);
    setState(() {
      _selectedIndex = nextIndex;
    });

    if (nextIndex == 0) {
      _refreshDashboard();
    }
  }

  void _toggleSidebar() {
    setState(() {
      _sidebarCollapsed = !_sidebarCollapsed;
    });
  }

  void _openNetworkSettings() {
    final user = context.read<AuthProvider>().currentUser;
    if (user?.role != UserRole.admin) return;
    _pageTransitionController.forward(from: 0);
    setState(() {
      _settingsInitialPane = 2; // Network / PC connection pane
      _selectedIndex = 16; // Settings screen index for admin
    });
  }

  /// Ctrl+K command palette. Navigates to whichever screen the user picked.
  Future<void> _openCommandPalette() async {
    final authProvider = context.read<AuthProvider>();
    final isAdmin = authProvider.currentUser?.role == UserRole.admin;
    final navLabels = isAdmin ? _adminNavLabels : _cashierNavLabels;
    final navIcons = isAdmin ? _adminNavIcons : _cashierNavIcons;

    final target = await showDialog<int>(
      context: context,
      builder: (_) => AppCommandPalette(
        isAdmin: isAdmin,
        labels: navLabels,
        icons: navIcons,
        selectedIndex: _selectedIndex,
      ),
    );
    if (target != null && mounted) {
      _handleNavigation(target);
    }
  }

  void _refreshDashboard() {
    Future.delayed(const Duration(milliseconds: 100), () {
      if (mounted) {
        final productProvider = context.read<ProductProvider>();
        final reportProvider = context.read<ReportsProvider>();
        final refundProvider = context.read<RefundReturnProvider>();
        productProvider.loadProducts();
        reportProvider.generateDailyReport(DateTime.now());
        refundProvider.loadRefunds();
      }
    });
  }

  List<Widget> _getAdminScreens() => [
        DashboardScreen(
          onNavigateToPos: () => _handleNavigation(1),
          onNavigateToRefunds: () => _handleNavigation(9),
          onNavigateToInventory: () => _handleNavigation(2),
          onNavigateToReports: () => _handleNavigation(15),
          onNavigateToSettings: () => _handleNavigation(16),
        ),
        const PosScreen(),
        const InventoryScreen(),
        const GrnScreen(),
        const BatchManagementScreen(),
        const ExpiryScreen(),
        const PurchaseOrderScreen(),
        const SupplierScreen(),
        const SupplierReturnsScreen(),
        const RefundReturnScreen(),
        const CustomerManagementScreen(),
        const ExpenseManagementScreen(),
        const WastageManagementScreen(),
        const RepackScreen(),
        const ReloadCardScreen(),
        const ReportsScreen(),
        SettingsScreen(
          initialPane: _settingsInitialPane,
          onBackToDashboard: () => _handleNavigation(0),
        ),
        const ShoppingBagScreen(),
        const ActivityLogScreen(),
        const DaySalesScreen(),
      ];

  List<Widget> _getCashierScreens() => [
        CashierDashboardScreen(
          onNavigateToPos: () => _handleNavigation(1),
          onNavigateToRefunds: () => _handleNavigation(6),
        ),
        const PosScreen(),
        const BillHistoryScreen(),
        const InventoryScreen(readOnly: true),
        const GrnScreen(),
        const ExpiryScreen(),
        const RefundReturnScreen(),
        const ExpenseManagementScreen(),
        const ReloadCardScreen(),
        const WastageManagementScreen(),
        const ProfileScreen(),
      ];

  Future<void> _handleLogout() async {
    final confirmed = await AppConfirmDialog.show(
      context,
      title: 'Logout',
      message: 'Are you sure you want to sign out of this POS session?',
      confirmLabel: 'Logout',
      cancelLabel: 'Stay Signed In',
      destructive: true,
      icon: Icons.logout_rounded,
    );

    if (confirmed && mounted) {
      await context.read<AuthProvider>().logout();
      if (mounted) {
        Navigator.of(context).pushReplacementNamed('/login');
      }
    }
  }

  @override
  Widget build(BuildContext context) => Consumer<AuthProvider>(
        builder: (context, authProvider, child) {
          final user = authProvider.currentUser;
          final isAdmin = user?.role == UserRole.admin;

          final navLabels = isAdmin ? _adminNavLabels : _cashierNavLabels;
          final navIcons = isAdmin ? _adminNavIcons : _cashierNavIcons;
          final screens = isAdmin ? _getAdminScreens() : _getCashierScreens();
          final safeIndex = _selectedIndex.clamp(0, navLabels.length - 1);

          if (_selectedIndex != safeIndex) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) {
                return;
              }
              setState(() {
                _selectedIndex = safeIndex;
              });
            });
          }

          return WillPopScope(
            onWillPop: () async => false,
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(
                  LogicalKeyboardKey.keyK,
                  control: true,
                ): _openCommandPalette,
              },
              child: Focus(
                autofocus: true,
                child: Scaffold(
                  body: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      AppSidebar(
                        isAdmin: isAdmin,
                        labels: navLabels,
                        icons: navIcons,
                        selectedIndex: safeIndex,
                        collapsed: _sidebarCollapsed,
                        onToggleCollapsed: _toggleSidebar,
                        onSelect: _handleNavigation,
                        userName: user?.fullName ?? user?.username ?? 'User',
                        onLogout: _handleLogout,
                      ),
                      Expanded(
                        child: Column(
                          children: [
                            AppTopBar(
                              title: navLabels[safeIndex],
                              userName: user?.fullName ?? 'User',
                              isAdmin: isAdmin,
                              onLogout: _handleLogout,
                              onOpenNetworkSettings:
                                  isAdmin ? _openNetworkSettings : null,
                              onOpenInventory: () =>
                                  // Admin index 2 is Inventory; for a cashier
                                  // index 2 is Bills and Inventory is 3.
                                  _handleNavigation(isAdmin ? 2 : 3),
                            ),
                            Expanded(
                              child: FutureBuilder<void>(
                                future: _initFuture,
                                builder: (context, snapshot) {
                                  if (snapshot.connectionState ==
                                      ConnectionState.waiting) {
                                    return const Center(
                                      child: CircularProgressIndicator(),
                                    );
                                  }
                                  if (snapshot.hasError) {
                                    return Center(
                                      child: Text(
                                        'Error: ${snapshot.error}',
                                      ),
                                    );
                                  }
                                  return SlideTransition(
                                    position: _slideAnimation,
                                    child: FadeTransition(
                                      opacity: _fadeAnimation,
                                      child: screens[safeIndex],
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
}

class ProfileScreen extends StatelessWidget {
  const ProfileScreen({super.key});

  @override
  Widget build(BuildContext context) => Consumer<AuthProvider>(
        builder: (context, authProvider, child) {
          final colors = context.appColors;
          final user = authProvider.currentUser;

          return SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const DashboardHeroPanel(
                  title: 'User Profile',
                  subtitle: 'Your account information and role access summary',
                  icon: Icons.person,
                  colors: [Color(0xFF4776E6), Color(0xFF8E54E9)],
                ),
                const SizedBox(height: 24),
                Center(
                  child: Container(
                    width: 100,
                    height: 100,
                    decoration: BoxDecoration(
                      color: colors.primary.withOpacity(0.2),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.person,
                      color: colors.primary,
                      size: 60,
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                GroceryCard(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        _ProfileItem(
                          label: 'Full  Name',
                          value: user?.fullName ?? '-',
                        ),
                        const Divider(),
                        _ProfileItem(
                          label: 'Username',
                          value: user?.username ?? '-',
                        ),
                        const Divider(),
                        _ProfileItem(
                          label: 'Role',
                          value: user?.role == UserRole.admin
                              ? 'Administrator'
                              : 'Cashier',
                        ),
                        const Divider(),
                        _ProfileItem(
                          label: 'Account Status',
                          value:
                              user?.isActive ?? false ? 'Active' : 'Inactive',
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      );
}

class _ProfileItem extends StatelessWidget {
  const _ProfileItem({
    required this.label,
    required this.value,
  });
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 14,
              color: colors.textSecondary,
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: colors.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class CashierDashboardScreen extends StatefulWidget {
  const CashierDashboardScreen({
    required this.onNavigateToPos,
    required this.onNavigateToRefunds,
    super.key,
  });

  final VoidCallback onNavigateToPos;
  final VoidCallback onNavigateToRefunds;

  @override
  State<CashierDashboardScreen> createState() => _CashierDashboardScreenState();
}

class _CashierDashboardScreenState extends State<CashierDashboardScreen>
    with SingleTickerProviderStateMixin {
  late AnimationController _entranceController;
  late Animation<double> _heroAnim;
  bool _customerDisplayOn = CustomerDisplayService.instance.isConnected;

  Widget _reveal(Animation<double> anim, Widget child) => FadeTransition(
        opacity: anim,
        child: SlideTransition(
          position:
              Tween<Offset>(begin: const Offset(0, 0.14), end: Offset.zero)
                  .animate(anim),
          child: child,
        ),
      );

  @override
  void initState() {
    super.initState();
    _entranceController = AnimationController(
      duration: const Duration(milliseconds: 600),
      vsync: this,
    )..forward();
    _heroAnim = CurvedAnimation(
      parent: _entranceController,
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void dispose() {
    _entranceController.dispose();
    super.dispose();
  }

  /// Pull-to-refresh re-syncs the customer display with the POS cart so both
  /// screens always show the same content.
  Future<void> _refresh() async {
    await CustomerDisplayService.instance.syncNow();
    if (mounted) {
      setState(() {
        _customerDisplayOn = CustomerDisplayService.instance.isConnected;
      });
    }
  }

  Future<void> _toggleCustomerDisplay() async {
    final on = await CustomerDisplayService.instance.toggle();
    if (!mounted) {
      return;
    }
    setState(() {
      _customerDisplayOn = on;
    });
    if (on) {
      unawaited(CustomerDisplayService.instance.syncNow());
    }
    final err = CustomerDisplayService.instance.lastError;
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(on
            ? 'Customer Display is now showing on the second screen'
            : err != null
                ? 'Customer Display could not open: $err'
                : 'Customer Display closed'),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final user = context.read<AuthProvider>().currentUser;

    return RefreshIndicator(
      onRefresh: _refresh,
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        child: _reveal(
          _heroAnim,
          _buildCashierHero(user: user),
        ),
      ),
    );
  }

  /// Cashier home: greeting + big touch-friendly action buttons only.
  /// Business statistics / daily-sales analytics stay admin-only.
  Widget _buildCashierHero({required User? user}) {
    final colors = context.appColors;
    final hasName = user?.fullName.trim().isNotEmpty ?? false;
    final initial =
        hasName ? user!.fullName.trim()[0].toString().toUpperCase() : '?';
    final name = hasName ? user!.fullName : 'Cashier';

    return Container(
      padding: const EdgeInsets.all(20),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: colors.primary,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: colors.primary.withValues(alpha: 0.24),
            blurRadius: 22,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Stack(
        children: [
          Positioned(
            right: -50,
            top: -60,
            child: _heroCircle(210, 0.07),
          ),
          Positioned(
            left: -40,
            bottom: -70,
            child: _heroCircle(180, 0.05),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    radius: 30,
                    backgroundColor: colors.surface,
                    child: Text(
                      initial,
                      style: TextStyle(
                        color: colors.primary,
                        fontSize: 26,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          greetingForHour(DateTime.now().hour),
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.92),
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          name,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 24,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          _headerDate(DateTime.now()),
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.85),
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.16),
                      borderRadius: BorderRadius.circular(30),
                    ),
                    child: const Text(
                      'CASHIER',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.2,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  ElevatedButton.icon(
                    onPressed: widget.onNavigateToPos,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: colors.surface,
                      foregroundColor: colors.primary,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 22, vertical: 18),
                      textStyle: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.bold),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    icon: const Icon(Icons.point_of_sale, size: 26),
                    label: const Text('Start Billing'),
                  ),
                  OutlinedButton.icon(
                    onPressed: widget.onNavigateToRefunds,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: BorderSide(color: Colors.white.withOpacity(0.7)),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 22, vertical: 18),
                      textStyle: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.bold),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    icon: const Icon(Icons.assignment_return, size: 26),
                    label: const Text('Refunds'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _toggleCustomerDisplay,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      backgroundColor: _customerDisplayOn
                          ? Colors.white.withOpacity(0.18)
                          : Colors.transparent,
                      side: BorderSide(color: Colors.white.withOpacity(0.7)),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 22, vertical: 18),
                      textStyle: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.bold),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    icon: Icon(_customerDisplayOn ? Icons.tv_off : Icons.tv,
                        size: 26),
                    label: Text(_customerDisplayOn
                        ? 'Close Customer Display'
                        : 'Open Customer Display'),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _heroCircle(double size, double opacity) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: Colors.white.withOpacity(opacity),
      ),
    );
  }

  String _headerDate(DateTime date) {
    const weekdays = [
      'Monday',
      'Tuesday',
      'Wednesday',
      'Thursday',
      'Friday',
      'Saturday',
      'Sunday'
    ];
    const months = [
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December'
    ];
    return '${weekdays[date.weekday - 1]}, ${date.day} '
        '${months[date.month - 1]} ${date.year}';
  }
}
