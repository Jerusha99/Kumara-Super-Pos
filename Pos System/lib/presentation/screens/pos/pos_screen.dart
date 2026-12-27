import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import '../../../core/constants/responsive.dart';
import '../../../core/utils/money_calculator.dart';
import '../../../data/database/database_service.dart';
import '../../../data/models/product.dart';
import '../../../data/models/shop_settings.dart';
import '../../../data/models/shopping_bag.dart';
import '../../../data/services/print_service.dart';
import '../../../data/services/scale_barcode.dart';
import '../../../data/services/sound_service.dart';
import '../../../data/services/supabase_sync_service.dart';
import '../../providers/auth_provider.dart';
import '../../providers/cash_drawer_coordinator.dart';
import '../../providers/category_provider.dart';
import '../../providers/customer_provider.dart';
import '../../providers/payment_provider.dart';
import '../../providers/product_provider.dart';
import '../../providers/reload_card_provider.dart';
import '../../providers/sales_provider.dart';
import '../../providers/settings_provider.dart';
import '../../providers/theme_provider.dart';
import '../../theme/app_colors.dart';
import '../../widgets/custom_widgets.dart';
import '../../widgets/payment_method_selector.dart';
import '../../widgets/product_image.dart';
import '../../widgets/reload_sell_dialog.dart';

// Intent classes for keyboard shortcuts
class ClearCartIntent extends Intent {
  const ClearCartIntent();
}

class ToggleFullScreenIntent extends Intent {
  const ToggleFullScreenIntent();
}

class ToggleDarkModeIntent extends Intent {
  const ToggleDarkModeIntent();
}

class HoldBillIntent extends Intent {
  const HoldBillIntent();
}

// Esc -> focus search and Tab -> amount received are intentionally NOT intents:
// the screen-level hardware handler (_handleGlobalKey) owns them, so they work
// even when focus is outside this screen's widget subtree. See that handler.

class PosScreen extends StatefulWidget {
  const PosScreen({super.key});

  @override
  State<PosScreen> createState() => _PosScreenState();
}

class _PosScreenState extends State<PosScreen> {
  late TextEditingController _paymentController;
  late TextEditingController _cardAmountController;
  late TextEditingController _discountController;
  late TextEditingController _customDiscountController;
  late TextEditingController _searchController;
  final FocusNode _searchFocus = FocusNode();
  final FocusNode _paymentFocus = FocusNode(debugLabel: 'amountReceived');
  final FocusNode _cardAmountFocus = FocusNode(debugLabel: 'cardAmount');

  /// Drives the cart list so a freshly scanned line can be scrolled into view.
  final ScrollController _cartScroll = ScrollController();
  String? _lastTopCartLineId;

  /// Guards against a double Enter / double tap opening the confirm bill twice.
  bool _confirmInFlight = false;

  late final SalesProvider _salesProvider;

  String? _selectedCustomerId;
  String? _selectedCategory;
  bool _isFullScreen = false;

  /// App-wide *early* key handler (see [FocusManager.addEarlyKeyEventHandler]).
  ///
  /// Returns [KeyEventResult.handled] for the keys it consumes. That matters:
  /// an early handler runs BEFORE the focus system, so `handled` genuinely
  /// stops the default action — in particular it stops Tab from also running
  /// the focus system's own traversal, which used to carry focus one step
  /// *past* the amount box no matter what we asked for.
  KeyEventResult _handleGlobalKey(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    if (event.logicalKey == LogicalKeyboardKey.f11) {
      unawaited(_toggleWindowFullScreen());
      return KeyEventResult.handled;
    }

    // Esc / Tab are handled here, at the app level, rather than through a
    // Shortcuts widget, because focus is often NOT inside this screen's widget
    // subtree — e.g. right after a sale the primary focus is the home route's
    // focus scope, which is an ANCESTOR of anything the POS builds, so key
    // events bubble *up* past the POS and a screen-level Shortcut never fires.
    // An early handler runs no matter where focus sits.
    //
    // Only act when the POS is the top-most route: if a dialog, menu or the
    // command palette is open, [ModalRoute.isCurrent] is false and Esc must go
    // on closing it and Tab must keep doing normal traversal. This screen is
    // only mounted while its tab is selected, so nothing fires on other
    // screens.
    if (_isPosRouteOnTop) {
      if (event.logicalKey == LogicalKeyboardKey.escape &&
          !HardwareKeyboard.instance.isShiftPressed) {
        _focusSearch();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.tab) {
        if (HardwareKeyboard.instance.isShiftPressed) {
          _focusSearch();
        } else if (_paymentFocus.hasFocus &&
            _cardAmountFocus.context != null &&
            _cardAmountFocus.canRequestFocus) {
          // Already on the amount box and a card box is on screen (split
          // payment): step on to it, so the whole till can be keyed in order.
          _cardAmountFocus.requestFocus();
          _cardAmountController.selection = TextSelection(
            baseOffset: 0,
            extentOffset: _cardAmountController.text.length,
          );
        } else {
          _focusAmountReceived();
        }
        return KeyEventResult.handled;
      }
    }

    return _handleArrowNavigation(event)
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  /// True when this screen's route is the top-most route (no dialog/menu above
  /// it), so POS-level Esc/Tab shortcuts are safe to act on.
  bool get _isPosRouteOnTop => ModalRoute.of(context)?.isCurrent ?? true;

  /// Drives keyboard focus with the arrow keys so the whole till can be worked
  /// without a mouse.
  ///
  /// On buttons and other controls Flutter already walks focus in the pressed
  /// direction, so this leaves those alone. Inside a text box the arrows
  /// normally move the caret instead, which used to trap the cashier in the
  /// amount field with no way to reach Pay. Here Up/Down step out of the box,
  /// and Left/Right step out only once the caret is already at the very start
  /// or end — so a mistyped digit can still be fixed with the arrow keys.
  bool _handleArrowNavigation(KeyEvent event) {
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null) return false;

    final direction = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => TraversalDirection.up,
      LogicalKeyboardKey.arrowDown => TraversalDirection.down,
      LogicalKeyboardKey.arrowLeft => TraversalDirection.left,
      LogicalKeyboardKey.arrowRight => TraversalDirection.right,
      _ => null,
    };
    if (direction == null) return false;

    final editable =
        primary.context?.findAncestorStateOfType<EditableTextState>();
    if (editable != null) {
      // Only step out of text boxes that belong to this POS screen. Other
      // screens' fields (and dialogs) keep their normal arrow-key behaviour,
      // which matters for multi-line boxes elsewhere in the app.
      if (primary.context?.findAncestorStateOfType<_PosScreenState>() == null) {
        return false;
      }
      final value = editable.textEditingValue;
      final selection = value.selection;
      final leaving = switch (direction) {
        TraversalDirection.up || TraversalDirection.down => true,
        TraversalDirection.left =>
          selection.isCollapsed && selection.baseOffset <= 0,
        TraversalDirection.right =>
          selection.isCollapsed && selection.baseOffset >= value.text.length,
      };
      if (!leaving) return false; // Let the box move its own caret.
    }

    return primary.focusInDirection(direction);
  }

  @override
  void initState() {
    super.initState();
    _paymentController = TextEditingController();
    _cardAmountController = TextEditingController();
    _discountController = TextEditingController();
    _customDiscountController = TextEditingController();
    _searchController = TextEditingController();

    _paymentController.addListener(() {
      if (mounted) {
        setState(() {});
      }
    });

    _cardAmountController.addListener(() {
      if (mounted) {
        setState(() {});
      }
    });

    _searchController.addListener(() {
      _filterProducts();
      if (mounted) {
        setState(() {});
      }
    });

    // Registered as an *early* key handler rather than a plain
    // `HardwareKeyboard` handler: an early handler runs before the focus
    // system, so returning true actually consumes the event. A plain
    // hardware handler cannot do that — its return value is ignored by the
    // focus tree, so Tab kept moving focus one step *past* the amount box.
    FocusManager.instance.addEarlyKeyEventHandler(_handleGlobalKey);

    _salesProvider = context.read<SalesProvider>();
    // Keep the newest cart line in view as it is scanned.
    _salesProvider.addListener(_onCartChanged);

    // App starts in fullscreen; mirror the window state in POS layout state.
    unawaited(_syncWindowFullScreenState());
    _focusBarcode();

    // Belt and braces for the "no categories on a morning start" gremlin: the
    // home screen now loads them at startup, but if the POS is somehow the
    // first thing to paint, fetch them here too rather than showing an empty
    // strip. Deferred to after the first frame so the notify does not land
    // mid-build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final categories = context.read<CategoryProvider>();
      if (categories.categories.isEmpty && !categories.isLoading) {
        unawaited(categories.loadCategories());
      }
    });
  }

  /// Jumps the cart list back to the top whenever the newest line changes, so
  /// the item the cashier just scanned is always visible without scrolling.
  void _onCartChanged() {
    if (!mounted) return;
    final items = _salesProvider.displayCartItems;
    final topId = items.isEmpty ? null : items.first.id;
    if (topId == _lastTopCartLineId) return;
    _lastTopCartLineId = topId;
    if (topId == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _cartScroll.hasClients) {
        _cartScroll.jumpTo(0);
      }
    });
  }

  Future<void> _syncWindowFullScreenState() async {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      return;
    }

    final isFullScreen = await windowManager.isFullScreen();
    if (!mounted) {
      return;
    }

    setState(() {
      _isFullScreen = isFullScreen;
    });
  }

  Future<void> _toggleWindowFullScreen() async {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      setState(() {
        _isFullScreen = !_isFullScreen;
      });
      return;
    }

    final isFullScreen = await windowManager.isFullScreen();
    if (isFullScreen) {
      await windowManager.setFullScreen(false);
      await windowManager.maximize();
      if (mounted) {
        setState(() {
          _isFullScreen = false;
        });
      }
      return;
    }

    await windowManager.setFullScreen(true);
    if (mounted) {
      setState(() {
        _isFullScreen = true;
      });
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_handleGlobalKey);

    _salesProvider.removeListener(_onCartChanged);

    _paymentController.dispose();
    _cardAmountController.dispose();
    _discountController.dispose();
    _customDiscountController.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    _paymentFocus.dispose();
    _cardAmountFocus.dispose();
    _cartScroll.dispose();
    super.dispose();
  }

  /// Keeps keyboard/scanner input flowing into the barcode box so a scan works
  /// without the cashier having to click the field first.
  void _focusBarcode() {
    Future.delayed(const Duration(milliseconds: 300), () {
      if (mounted && !_searchFocus.hasFocus) {
        _searchFocus.requestFocus();
      }
    });
  }

  /// Escape: put the caret back in the scan box immediately (no delay — the
  /// cashier pressed a key expecting the cursor to be there now) and select
  /// whatever is in it, so the next keystroke starts a fresh search or scan.
  void _focusSearch() {
    if (!mounted) return;
    _searchFocus.requestFocus();
    _searchController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _searchController.text.length,
    );
  }

  /// Tab: jump to the amount the customer handed over, ready to be typed over.
  void _focusAmountReceived() {
    if (!mounted) return;
    _paymentFocus.requestFocus();
    _paymentController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _paymentController.text.length,
    );
  }

  void _filterProducts() {
    final query = _searchController.text.toLowerCase();
    context.read<ProductProvider>().searchProducts(query);
  }

  /// Clears the scan/search box and puts the cursor back in it so the next
  /// scan starts on a clean field.
  ///
  /// Unfocusing before clearing resets the platform text-input connection; on
  /// Windows a stale composing region can otherwise repaint the just-scanned
  /// barcode back into the box a moment after [TextEditingController.clear].
  void _resetSearchBox() {
    _searchController.clear();
    _filterProducts();
    _searchFocus.unfocus();
    _focusBarcode();
  }

  Future<void> _handleBarcodeScan(String barcode) async {
    final code = barcode.trim();

    // Clear the box *before* doing any async work. The scanner has already
    // handed us the code, so the field no longer needs it, and this guarantees
    // the barcode can never be left sitting in the box if a later step
    // (product lookup, beep, network call) throws.
    _resetSearchBox();

    if (code.isEmpty) return;

    try {
      // A label from the weighing scale carries the item and its weight in one
      // barcode. Decode it first; if it is not a scale label, fall through to
      // the ordinary product lookup.
      if (await _tryAddScaleBarcode(code)) return;

      final productProvider = context.read<ProductProvider>();
      final product = await productProvider.getProductByCode(code);

      if (product != null && product.quantity > 0) {
        if (product.soldByWeight) {
          final weight = await _promptWeight(product);
          if (weight == null) return;
          await context
              .read<SalesProvider>()
              .addToCart(product, quantity: weight);
        } else if (product.isBreakBulk) {
          // Only the box carries a barcode; let the cashier pick a whole box
          // or single pieces taken from it.
          final loose = await _promptBoxOrSingle(product);
          if (loose == null) return; // cancelled
          await context.read<SalesProvider>().addToCart(product, loose: loose);
        } else {
          await context.read<SalesProvider>().addToCart(product);
        }
        await SoundService.playBeep();
        _showSnackBar('${product.name} added to cart', isSuccess: true);
      } else {
        // Not a grocery item — it may be a bulk shopping-bag bundle the owner
        // barcoded. Scanning one puts the bundle on the bill exactly like an
        // item: the customer is charged the bundle price and the bundle stock
        // comes down inside completeSale. An out-of-stock bundle warns and adds
        // nothing, the same as an out-of-stock grocery item.
        final bag = await DatabaseService().getShoppingBagByBarcode(code);
        if (bag != null) {
          final sales = context.read<SalesProvider>();
          // Count the bundles already on the bill, so the till never sells more
          // bundles of this bag than are actually on the shelf.
          final alreadyOnBill = sales.cartItems
              .where((i) => i.isBag && i.bagId == bag.id)
              .fold<double>(0, (s, i) => s + i.quantity);
          if (bag.quantity - alreadyOnBill <= 0) {
            await SoundService.playError();
            _showSnackBar(bag.quantity <= 0
                ? '${bag.label} — bag out of stock'
                : '${bag.label} — only ${fmtQty(bag.quantity)} left, already '
                    'on the bill');
            return;
          }
          await sales.addBagChargeToCart(
            price: bag.price,
            label: bag.label,
            bagId: bag.id,
            bagCost: bag.buyingPrice,
          );
          await SoundService.playBeep();
          _showSnackBar('${bag.label} added to cart', isSuccess: true);
          return;
        }
        await SoundService.playError();
        _showSnackBar('Product not found or out of stock');
      }
    } finally {
      if (mounted) _resetSearchBox();
    }
  }

  /// Tries to read [code] as a barcode printed by the label scale (item + weight
  /// in one). Returns true when the scan was consumed by the scale path — even
  /// if it only reported "out of stock" — and false when [code] is an ordinary
  /// product barcode that should be looked up normally.
  Future<bool> _tryAddScaleBarcode(String code) async {
    // Read the label-scale layout fresh from the database on every scan. On a
    // cashier PC the layout is copied from the admin by the catalog sync, and
    // using a possibly-stale cached copy here is what let a freshly-synced
    // layout be ignored until the app was restarted.
    final providerSettings = context.read<SettingsProvider>().settings;
    ShopSettings settings;
    try {
      settings = await DatabaseService().getShopSettings();
    } catch (_) {
      settings = providerSettings;
    }
    if (!settings.scaleBarcodeEnabled) return false;
    // Cheap reject before doing any database work.
    if (code.length != settings.scaleBarcodeLength) return false;

    final config = ScaleBarcodeConfig(
      enabled: true,
      prefix: settings.scaleBarcodePrefix,
      totalLength: settings.scaleBarcodeLength,
      itemLength: settings.scaleBarcodeItemLength,
      priceMode: settings.scaleBarcodePriceMode,
      checkDigit: settings.scaleBarcodeCheckDigit,
    );

    final productProvider = context.read<ProductProvider>();
    for (final itemLength in ScaleBarcodeParser.candidateItemLengths(config)) {
      final parsed =
          ScaleBarcodeParser.decode(code, config, itemLength: itemLength);
      if (parsed == null) continue;

      final product = await _findScaleProduct(productProvider, parsed.itemCode);
      if (product == null) continue; // wrong split; try the next width

      if (product.quantity <= 0) {
        await SoundService.playError();
        _showSnackBar('${product.name} is out of stock');
        return true;
      }

      final double quantity;
      if (parsed.priceMode) {
        if (product.sellingPrice <= 0) continue;
        quantity = parsed.price / product.sellingPrice;
      } else {
        quantity = parsed.weightKg;
      }
      if (quantity <= 0) continue;

      await context
          .read<SalesProvider>()
          .addToCart(product, quantity: quantity);
      await SoundService.playBeep();
      final detail = parsed.priceMode
          ? 'Rs. ${parsed.price.toStringAsFixed(2)}'
          : '${MoneyCalculator.formatQty(quantity, byWeight: true)} kg';
      _showSnackBar('${product.name} added ($detail)', isSuccess: true);
      return true;
    }
    return false;
  }

  /// Finds the product whose code matches a scale label's item/PLU code,
  /// tolerating a scale that zero-pads the code (e.g. label `00101` → `101`).
  Future<Product?> _findScaleProduct(
    ProductProvider provider,
    String itemCode,
  ) async {
    final direct = await provider.getProductByCode(itemCode);
    if (direct != null) return direct;
    // The label and the product barcode may differ only in leading zeros (a
    // scale may zero-pad its PLU, and the item may be entered with a different
    // number of zeros), so fall back to a leading-zero-tolerant match.
    return provider.getProductByBarcodeLoose(itemCode);
  }

  Future<void> _processSale() async {
    final salesProvider = context.read<SalesProvider>();
    final paymentProvider = context.read<PaymentProvider>();
    final customerProvider = context.read<CustomerProvider>();

    if (salesProvider.cartItems.isEmpty) {
      _showSnackBar('Cart is empty');
      return;
    }

    final check = _validatePayment(salesProvider, paymentProvider);
    if (check == null) return; // The reason was already shown to the cashier.
    final paymentAmount = check.paymentAmount;
    final cashAmount = check.cashAmount;
    final cardAmount = check.cardAmount;
    final method = paymentProvider.selectedPaymentMethod;

    final customer = _selectedCustomerId != null
        ? customerProvider.getCustomerById(_selectedCustomerId!)
        : null;

    try {
      final authProvider = context.read<AuthProvider>();
      final user = authProvider.currentUser;

      if (user == null) {
        _showSnackBar('User not authenticated');
        return;
      }

      final saleTotal = salesProvider.total;

      // Trigger precise calculation path before processing to validate behavior.
      MoneyCalculator.calculateChange(paymentAmount, saleTotal);

      // Get payment method from PaymentProvider
      final paymentMethod =
          method == PaymentMethod.split ? 'Cash + Card' : method.displayName;
      final paymentNotes = _buildPaymentNotes(
        paymentProvider,
        cashPortion: cashAmount,
        cardPortion: cardAmount,
      );

      final ok = await salesProvider.processSale(
        cashierId: user.id,
        cashierName: user.fullName,
        amountReceived: paymentAmount,
        paymentMethod: paymentMethod,
        notes: paymentNotes,
        customerName: customer?.name ?? '',
        customerPhone: customer?.phone ?? '',
        cashAmount: cashAmount,
        cardAmount: cardAmount,
      );

      if (!ok) {
        if (mounted) {
          _showSnackBar(
            'Sale failed. Cart was kept - please check and retry.',
          );
        }
        return;
      }

      if (!mounted) return;

      if (customer != null) {
        await customerProvider.updateCustomerPurchaseStats(
          customerId: customer.id,
          amountSpent: saleTotal,
        );
      }

      if (!mounted) return;
      await SoundService.playSuccess();
      if (!mounted) return;

      // Show the bill preview immediately so the cashier can tap Print.
      final settingsProvider = context.read<SettingsProvider>();
      await _showDetailedBillDialog(salesProvider, settingsProvider);

      if (!mounted) return;

      // Refresh stock so the grid reflects the sale after the dialog closes.
      await context.read<ProductProvider>().loadProducts();
      if (!mounted) return;

      _showSnackBar('Sale completed successfully', isSuccess: true);

      _clearForm();
      // Reset payment method after sale
      paymentProvider.reset();
    } catch (e) {
      if (mounted) {
        _showSnackBar('Error processing sale: $e');
      }
    }
  }

  /// Checks the entered payment against the bill total.
  ///
  /// Returns the amounts to record, or null after showing the cashier exactly
  /// what is wrong (no amount, insufficient cash, a split that does not add
  /// up). Shared by the Pay button and the Enter key so both behave the same.
  ({double paymentAmount, double cashAmount, double cardAmount})?
      _validatePayment(
    SalesProvider salesProvider,
    PaymentProvider paymentProvider,
  ) {
    final method = paymentProvider.selectedPaymentMethod;
    final total = salesProvider.total;

    if (method == PaymentMethod.card) {
      // Card payments are always for the exact total.
      return (paymentAmount: total, cashAmount: 0, cardAmount: total);
    }

    if (method == PaymentMethod.split) {
      final cashAmount =
          double.tryParse(_paymentController.text) ?? double.negativeInfinity;
      final cardAmount = double.tryParse(_cardAmountController.text) ??
          double.negativeInfinity;
      if (cashAmount < 0 || cardAmount < 0) {
        _showSnackBar('Please enter the Cash and Card amounts');
        return null;
      }
      final paymentAmount = cashAmount + cardAmount;
      if (!MoneyCalculator.isPaymentSufficient(paymentAmount, total)) {
        _showSnackBar(
          'Cash + Card is less than the total (need ${MoneyCalculator.formatCurrency(total)})',
        );
        return null;
      }
      return (
        paymentAmount: paymentAmount,
        cashAmount: cashAmount,
        cardAmount: cardAmount,
      );
    }

    if (_paymentController.text.isEmpty) {
      _showSnackBar('Please enter payment amount');
      return null;
    }
    final paymentAmount =
        double.tryParse(_paymentController.text) ?? double.negativeInfinity;
    if (paymentAmount < 0) {
      _showSnackBar('Invalid payment amount');
      return null;
    }
    // Use precise money calculation for payment validation.
    if (!MoneyCalculator.isPaymentSufficient(paymentAmount, total)) {
      _showSnackBar(
        'Insufficient payment amount (need ${MoneyCalculator.formatCurrency(total)})',
      );
      return null;
    }
    return (
      paymentAmount: paymentAmount,
      cashAmount: paymentAmount,
      cardAmount: 0,
    );
  }

  /// Pay path shared by the green Pay button and the Enter key: the bill is
  /// shown for confirmation first, and the sale is saved only after the
  /// cashier confirms it.
  Future<void> _confirmSale() async {
    if (_confirmInFlight) return;
    final salesProvider = context.read<SalesProvider>();
    if (salesProvider.cartItems.isEmpty) {
      _showSnackBar('Cart is empty');
      return;
    }
    final paymentProvider = context.read<PaymentProvider>();
    final check = _validatePayment(salesProvider, paymentProvider);
    if (check == null) return;

    _confirmInFlight = true;
    try {
      final confirmed = await _showSaleConfirmDialog(
        salesProvider,
        paymentProvider,
        check.paymentAmount,
      );
      if (confirmed != true || !mounted) return;
      await _processSale();
    } finally {
      _confirmInFlight = false;
    }
  }

  /// "Bill" step: a compact, keyboard-friendly preview of the bill. Returns
  /// true when the cashier chooses to complete the sale.
  Future<bool?> _showSaleConfirmDialog(
    SalesProvider salesProvider,
    PaymentProvider paymentProvider,
    double received,
  ) {
    final colors = context.appColors;
    final currency = context.read<SettingsProvider>().settings.currencySymbol;
    final total = salesProvider.total;
    final change = MoneyCalculator.calculateChange(received, total);
    final label = paymentProvider.selectedPaymentMethod == PaymentMethod.split
        ? 'Cash + Card'
        : 'Paid';

    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: colors.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: colors.border),
        ),
        titlePadding: const EdgeInsets.fromLTRB(24, 22, 24, 12),
        contentPadding: const EdgeInsets.fromLTRB(24, 0, 24, 18),
        actionsPadding: const EdgeInsets.fromLTRB(24, 0, 24, 22),
        title: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: colors.primarySoft,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(
                Icons.receipt_long_rounded,
                color: colors.onPrimarySoft,
                size: 22,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Confirm Sale',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: colors.textPrimary,
                    ),
                  ),
                  Text(
                    '${salesProvider.cartItems.length} item'
                    '${salesProvider.cartItems.length == 1 ? '' : 's'}  ·  '
                    '${paymentProvider.selectedPaymentMethod.displayName}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: colors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                constraints: const BoxConstraints(maxHeight: 240),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: colors.surfaceMuted,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: colors.border),
                ),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: salesProvider.cartItems.length,
                  separatorBuilder: (_, __) => Divider(
                    height: 14,
                    color: colors.border,
                  ),
                  itemBuilder: (context, index) {
                    final item = salesProvider.cartItems[index];
                    return Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${item.product.name}  × ${_cartLineQtyLabel(item)}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: colors.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Text(
                          '$currency ${item.total.toStringAsFixed(2)}',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: colors.primary,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: 14),
              _confirmRow('Subtotal',
                  '$currency ${salesProvider.subtotal.toStringAsFixed(2)}'),
              if (salesProvider.totalDiscount > 0)
                _confirmRow(
                  'Discount',
                  '-$currency ${salesProvider.totalDiscount.toStringAsFixed(2)}',
                ),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Divider(height: 1, color: colors.border),
              ),
              _confirmRow(
                'Total Amount',
                '$currency ${total.toStringAsFixed(2)}',
                bold: true,
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: colors.primarySoft,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: colors.primary.withValues(alpha: 0.25),
                  ),
                ),
                child: Column(
                  children: [
                    _confirmRow(
                      label,
                      '$currency ${received.toStringAsFixed(2)}',
                    ),
                    const SizedBox(height: 2),
                    _confirmRow(
                      'Change',
                      '$currency ${change.toStringAsFixed(2)}',
                      bold: true,
                      highlight: true,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          Row(
            children: [
              Expanded(
                child: _FocusRing(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      backgroundColor: colors.surfaceMuted,
                      foregroundColor: colors.textPrimary,
                      side: BorderSide(color: colors.border),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: () => Navigator.pop(dialogContext, false),
                    child: const Text('Cancel'),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 2,
                child: _FocusRing(
                  child: FilledButton.icon(
                    autofocus: true,
                    style: FilledButton.styleFrom(
                      backgroundColor: colors.primary,
                      foregroundColor: colors.onPrimary,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: () => Navigator.pop(dialogContext, true),
                    icon: const Icon(Icons.check_circle_outline_rounded),
                    label: const Text(
                      'Complete Sale',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _confirmRow(
    String label,
    String value, {
    bool bold = false,
    bool highlight = false,
  }) {
    final colors = context.appColors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: colors.textSecondary,
                fontWeight: bold ? FontWeight.w700 : FontWeight.normal,
              ),
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontWeight: bold || highlight ? FontWeight.w800 : FontWeight.w600,
              color: highlight ? colors.primary : null,
            ),
          ),
        ],
      ),
    );
  }

  String _buildPaymentNotes(
    PaymentProvider paymentProvider, {
    double cashPortion = 0,
    double cardPortion = 0,
  }) {
    final buffer = <String>[];
    if (paymentProvider.selectedPaymentMethod == PaymentMethod.split) {
      buffer.add('Cash: ${cashPortion.toStringAsFixed(2)}');
      buffer.add('Card: ${cardPortion.toStringAsFixed(2)}');
    }
    if (paymentProvider.paymentDetails.isNotEmpty) {
      buffer.addAll(paymentProvider.paymentDetails.entries
          .map((entry) => '${entry.key}: ${entry.value}'));
    }
    if (buffer.isEmpty) {
      return '';
    }
    return 'Payment method: ${paymentProvider.selectedPaymentMethod.displayName}\n${buffer.join(' | ')}';
  }

  void _clearForm() {
    if (!mounted) return;
    _paymentController.clear();
    _cardAmountController.clear();
    _discountController.clear();
    _customDiscountController.clear();
    _searchController.clear();
    context.read<ProductProvider>().clearFilter();
    setState(() {
      _selectedCustomerId = null;
      _selectedCategory = null;
    });
    context.read<SalesProvider>().clearCart();
    _focusBarcode();
  }

  /// Small toast shown as an overlay at the top-right of the screen (over
  /// the cart column) instead of a bottom snackbar.
  void _showSnackBar(String message, {bool isSuccess = false}) {
    if (!mounted) return;
    final overlay = Overlay.of(context);
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _PosToast(
        message: message,
        isSuccess: isSuccess,
      ),
    );
    overlay.insert(entry);
    Timer(const Duration(seconds: 3), () {
      if (entry.mounted) entry.remove();
    });
  }

  /// Bill discount dialog — accepts either an exact rupee amount or an exact
  /// percentage.
  ///
  /// Order and keyboard flow are deliberate for a busy counter: Amount (Rs)
  /// comes first because that is what cashiers reach for, the value field is
  /// focused the moment the dialog opens, and pressing Enter there only walks
  /// the caret onto OK — a second Enter confirms.
  Future<void> _showDiscountDialog() async {
    bool isPercent = false;
    final valueFocus = FocusNode();
    final okFocus = FocusNode();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Bill Discount'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment<bool>(
                    value: false,
                    label: Text('Amount (Rs)'),
                    icon: Icon(Icons.payments_outlined, size: 18),
                  ),
                  ButtonSegment<bool>(
                    value: true,
                    label: Text('Percent'),
                    icon: Icon(Icons.percent, size: 18),
                  ),
                ],
                selected: {isPercent},
                onSelectionChanged: (selection) {
                  setDialogState(() => isPercent = selection.first);
                },
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _customDiscountController,
                focusNode: valueFocus,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: isPercent
                      ? 'Discount percentage (0-100)'
                      : 'Discount amount',
                  prefixText: isPercent ? '% ' : 'Rs ',
                  border: const OutlineInputBorder(),
                ),
                // Enter never applies on its own — it hands the caret to OK.
                onSubmitted: (_) => okFocus.requestFocus(),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              focusNode: okFocus,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('OK'),
            ),
          ],
        ),
      ),
    );
    valueFocus.dispose();
    okFocus.dispose();

    if (confirmed != true || !mounted) return;
    final value = double.tryParse(_customDiscountController.text) ?? -1;
    _customDiscountController.clear();
    final sales = context.read<SalesProvider>();
    if (isPercent) {
      if (value >= 0 && value <= 100) {
        sales.applyQuickDiscount(value);
        _showSnackBar(
            'Discount ${value.toStringAsFixed(1)}% applied · '
            '-Rs ${sales.billDiscount.toStringAsFixed(2)}',
            isSuccess: true);
      } else {
        _showSnackBar('Enter a percentage between 0 and 100');
      }
    } else {
      if (value >= 0 && value <= sales.subtotal) {
        sales.applyCustomDiscount(value);
        _showSnackBar(
            'Discount of Rs ${sales.billDiscount.toStringAsFixed(2)} applied',
            isSuccess: true);
      } else {
        _showSnackBar('Enter an amount between 0 and the subtotal');
      }
    }
  }

  Future<void> _showDetailedBillDialog(
    SalesProvider salesProvider,
    SettingsProvider settingsProvider,
  ) async {
    final colors = context.appColors;
    final lastSale = salesProvider.lastSale;
    if (lastSale == null) {
      _showSnackBar('No sale to show');
      return;
    }

    final printService = PrintService();
    final receiptText = printService.generateReceiptText(
      lastSale,
      settingsProvider.settings,
    );

    await showDialog(
      context: context,
      builder: (context) {
        final currency = settingsProvider.settings.currencySymbol;
        return AlertDialog(
          title: const Text('Bill Details'),
          content: SizedBox(
            width: 560,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Invoice: ${lastSale.invoiceLabel}'),
                Text('Cashier: ${lastSale.cashierName}'),
                Text('Items: ${lastSale.items.length}'),
                const SizedBox(height: 8),
                Text(
                  'Total: $currency ${lastSale.totalAmount.toStringAsFixed(2)}',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                Text(
                  'Paid: $currency ${lastSale.amountReceived.toStringAsFixed(2)}',
                ),
                Text(
                  'Change: $currency ${lastSale.balance.toStringAsFixed(2)}',
                ),
                const SizedBox(height: 12),
                Text(
                  'Choose how to complete this bill:',
                  style: TextStyle(
                    color: colors.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Nothing prints until you ask: Enter or the green button '
                  'finishes without a receipt, → then Enter prints one.',
                  style: TextStyle(
                    color: colors.textSecondary,
                    fontSize: 12,
                    fontStyle: FontStyle.italic,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Detailed Receipt Preview',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                Container(
                  height: 320,
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: colors.surfaceMuted,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: colors.border),
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        Image.asset(
                          'assets/images/new_shop_logo.png',
                          height: 64,
                        ),
                        const SizedBox(height: 6),
                        SelectableText(
                          receiptText,
                          style: const TextStyle(
                            fontFamily: 'Courier',
                            fontSize: 12,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            // Nothing ever prints on its own: "Without Bill" is FIRST and
            // focused, so Enter (or a tap on the green button) just closes the
            // dialog with no print. The cashier has to step over to "Print
            // Bill" deliberately to get a receipt. The focused choice paints
            // green while the other stays white, so moving between them with
            // the arrow keys is unmistakable.
            _SaleChoiceButton(
              label: 'Without Bill',
              icon: Icons.check_circle_outline,
              autofocus: true,
              onPressed: () => Navigator.pop(context),
            ),
            _SaleChoiceButton(
              label: 'Print Bill',
              icon: Icons.print,
              onPressed: () {
                Navigator.pop(context);
                _printBill(salesProvider, settingsProvider);
              },
            ),
          ],
        );
      },
    );
  }

  Future<void> _printBill(
    SalesProvider salesProvider,
    SettingsProvider settingsProvider, {
    bool isReprint = false,
  }) async {
    try {
      final lastSale = salesProvider.lastSale;
      if (lastSale == null) {
        _showSnackBar('No sale to print');
        return;
      }

      final printService = PrintService();
      final printers = printService.listPrinters();
      final settings = settingsProvider.settings;

      // Determine which printer to use: the configured one if present and
      // available, otherwise the best receipt printer available.
      final printerName =
          printService.selectPrinter(printers, settings.printerName);

      if (printerName.isEmpty) {
        _showSnackBar('No printer found. Install your printer first.');
        return;
      }

      final ok = printService.printSale(
        lastSale,
        settings,
        printerName,
        logoBytes: await _loadLogoBytes(),
      );
      if (!ok) {
        await _showPrintFailureDialog(
          printService.lastPrintError ??
              'The bill could not be sent to the printer.',
          salesProvider,
          settingsProvider,
        );
        return;
      }

      // Pop the cash drawer as soon as the receipt job is accepted — do NOT
      // wait for the health watch below. The pulse is its own spooler job, so
      // it queues behind the bill and the till opens with the receipt.
      // Awaiting verifyPrint() first is what made the drawer take ~4s to move:
      // verifyPrinterHealth always runs its full window (default 4s) even on a
      // perfectly healthy printer, so the pulse was sent only afterwards.
      // Exactly-once per sale is still guaranteed by the drawer_events row, so
      // a reprint or a double tap can never open the till twice.
      final drawerFuture = isReprint
          ? null
          : CashDrawerCoordinator().openAfterSale(
              sale: lastSale,
              isCardOnly:
                  !lastSale.isSplitPayment && lastSale.paymentMethod == 'Card',
              settings: settings,
            );

      // A job can be accepted by the spooler and still fail mid-print (paper
      // runs out, printer goes offline). Watch the printer briefly so that is
      // reported instead of a false success.
      final problem = await printService.verifyPrint(printerName);
      if (problem != null) {
        await _showPrintFailureDialog(
          problem,
          salesProvider,
          settingsProvider,
        );
        return;
      }

      // Make sure the drawer bookkeeping finished before we report success.
      if (drawerFuture != null) await drawerFuture;

      _showSnackBar(
        isReprint ? 'Bill reprinted successfully' : 'Bill printed successfully',
        isSuccess: true,
      );
    } catch (e) {
      _showSnackBar('Error printing bill: $e');
    }
  }

  /// Shown when a bill does not print (e.g. the roll ran out mid-print). The
  /// cashier can fix the printer and reprint the last bill without redoing
  /// the sale.
  Future<void> _showPrintFailureDialog(
    String message,
    SalesProvider salesProvider,
    SettingsProvider settingsProvider,
  ) async {
    final colors = context.appColors;
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: Icon(Icons.error_outline, color: colors.danger, size: 40),
        title: const Text('Bill not printed'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(message),
            const SizedBox(height: 12),
            Text(
              'Fix the printer, then tap "Reprint" to print the last bill '
              'again. The sale itself has been saved.',
              style: TextStyle(fontSize: 12, color: colors.textSecondary),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: colors.primary,
            ),
            onPressed: () {
              Navigator.pop(dialogContext);
              unawaited(
                _printBill(
                  salesProvider,
                  settingsProvider,
                  isReprint: true,
                ),
              );
            },
            icon: const Icon(Icons.print),
            label: const Text('Reprint'),
          ),
        ],
      ),
    );
  }

  void _reprintLastBill() {
    final salesProvider = context.read<SalesProvider>();
    final settingsProvider = context.read<SettingsProvider>();
    if (salesProvider.lastSale == null) {
      _showSnackBar('No bill to reprint yet');
      return;
    }
    unawaited(
      _printBill(salesProvider, settingsProvider, isReprint: true),
    );
  }

  Future<Uint8List?> _loadLogoBytes() async {
    try {
      final data = await rootBundle.load('assets/images/new_shop_logo.png');
      return data.buffer.asUint8List();
    } catch (_) {
      return null;
    }
  }

  Future<void> _showHeldBillsDialog() async {
    final heldBills = context.read<SalesProvider>().heldBills;

    if (heldBills.isEmpty) {
      _showSnackBar('No held bills');
      return;
    }

    final colors = context.appColors;
    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: colors.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: colors.border),
        ),
        title: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: colors.accentSoft,
                shape: BoxShape.circle,
              ),
              child: Icon(Icons.pause_rounded, color: colors.warning, size: 22),
            ),
            const SizedBox(width: 12),
            Text(
              'Held Bills',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: colors.textPrimary,
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 440,
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: heldBills.length,
            separatorBuilder: (_, __) => const SizedBox(height: 10),
            itemBuilder: (context, index) {
              final bill = heldBills[index];
              return Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.surfaceMuted,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: colors.border),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: colors.accent,
                        shape: BoxShape.circle,
                      ),
                      child: Text(
                        'H${index + 1}',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          color: colors.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            bill.customerName ?? 'Held Bill ${index + 1}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 13.5,
                              color: colors.textPrimary,
                            ),
                          ),
                          Text(
                            '${bill.items.length} item${bill.items.length == 1 ? '' : 's'} · Rs. ${bill.total.toStringAsFixed(2)}',
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                      style: FilledButton.styleFrom(
                        backgroundColor: colors.primarySoft,
                        foregroundColor: colors.onPrimarySoft,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        shape: const StadiumBorder(),
                      ),
                      onPressed: () {
                        context.read<SalesProvider>().resumeBill(bill);
                        Navigator.pop(context);
                        _showSnackBar('Bill resumed', isSuccess: true);
                      },
                      child: const Text('Resume'),
                    ),
                    IconButton(
                      tooltip: 'Delete held bill',
                      icon: Icon(Icons.delete_outline_rounded,
                          color: colors.danger, size: 20),
                      onPressed: () {
                        context.read<SalesProvider>().removeHeldBill(bill.id);
                        Navigator.pop(context);
                      },
                    ),
                  ],
                ),
              );
            },
          ),
        ),
        actions: [
          OutlinedButton(
            style: OutlinedButton.styleFrom(shape: const StadiumBorder()),
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Shortcuts(
        shortcuts: {
          // NOTE: Esc -> focus search and Tab -> amount received are NOT bound
          // here on purpose. They are handled by the screen-level early key
          // handler (_handleGlobalKey) instead, because focus is often outside
          // this widget subtree — and a Shortcut here would also fire while a
          // dialog is open, stealing Esc from the dialog's own close.
          LogicalKeySet(LogicalKeyboardKey.alt, LogicalKeyboardKey.keyF):
              const ToggleFullScreenIntent(),
          LogicalKeySet(LogicalKeyboardKey.alt, LogicalKeyboardKey.keyD):
              const ToggleDarkModeIntent(),
          LogicalKeySet(LogicalKeyboardKey.alt, LogicalKeyboardKey.keyH):
              const HoldBillIntent(),
        },
        child: Actions(
          actions: {
            ClearCartIntent: CallbackAction<ClearCartIntent>(
              onInvoke: (intent) {
                context.read<SalesProvider>().clearCart();
                return null;
              },
            ),
            ToggleFullScreenIntent: CallbackAction<ToggleFullScreenIntent>(
              onInvoke: (intent) {
                unawaited(_toggleWindowFullScreen());
                return null;
              },
            ),
            ToggleDarkModeIntent: CallbackAction<ToggleDarkModeIntent>(
              onInvoke: (intent) {
                context.read<ThemeProvider>().toggleDarkMode();
                return null;
              },
            ),
            HoldBillIntent: CallbackAction<HoldBillIntent>(
              onInvoke: (intent) {
                context.read<SalesProvider>().holdBill();
                _showSnackBar('Bill held', isSuccess: true);
                return null;
              },
            ),
          },
          child: Scaffold(
            appBar: _buildAppBar(),
            body: _buildBody(),
          ),
        ),
      );

  PreferredSizeWidget _buildAppBar() {
    final colors = context.appColors;
    final shopName = context.select<SettingsProvider, String>(
      (s) => s.settings.shopName.trim(),
    );
    final title = shopName.isEmpty ? 'SUPERMARKET POS' : shopName.toUpperCase();

    return AppBar(
      toolbarHeight: 56,
      backgroundColor: colors.surface,
      foregroundColor: colors.textPrimary,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      bottom: PreferredSize(
        preferredSize: const Size.fromHeight(1),
        child: Container(height: 1, color: colors.border),
      ),
      title: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: colors.primarySoft,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              Icons.shopping_basket_rounded,
              color: colors.onPrimarySoft,
              size: 18,
            ),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: FontWeight.w800,
                letterSpacing: 0.4,
                fontSize: 15,
                color: colors.textPrimary,
              ),
            ),
          ),
        ],
      ),
      actions: [
        _posHeaderAction(
          tooltip: 'Toggle Full-Screen (F11)',
          icon: _isFullScreen
              ? Icons.fullscreen_exit_rounded
              : Icons.fullscreen_rounded,
          onPressed: () => unawaited(_toggleWindowFullScreen()),
        ),
        const SizedBox(width: 6),
        _posHeaderAction(
          tooltip: 'Reprint Last Bill',
          icon: Icons.receipt_long_outlined,
          onPressed: _reprintLastBill,
        ),
        const SizedBox(width: 6),
        Consumer<SalesProvider>(
          builder: (context, salesProvider, _) {
            final count = salesProvider.heldBills.length;
            return Tooltip(
              message: 'View Held Bills',
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: _showHeldBillsDialog,
                child: Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: count > 0 ? colors.accentSoft : colors.surfaceMuted,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: count > 0
                          ? colors.accent.withValues(alpha: 0.8)
                          : colors.border,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.pause_circle_outline_rounded,
                        size: 18,
                        color: count > 0
                            ? colors.warning
                            : colors.textSecondary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        count > 0 ? 'Held ($count)' : 'Held',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: count > 0
                              ? colors.textPrimary
                              : colors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(width: 10),
        Consumer<AuthProvider>(
          builder: (context, auth, _) {
            final name = auth.currentUser?.fullName ?? 'Cashier';
            final initials = name
                .split(' ')
                .where((w) => w.isNotEmpty)
                .take(2)
                .map((w) => w[0].toUpperCase())
                .join();
            return Padding(
              padding: const EdgeInsets.only(right: 14),
              child: Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: colors.surfaceMuted,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: colors.border),
                ),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 12,
                      backgroundColor: colors.primarySoft,
                      child: Text(
                        initials.isEmpty ? 'C' : initials,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: colors.onPrimarySoft,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      name,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: colors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _posHeaderAction({
    required String tooltip,
    required IconData icon,
    required VoidCallback onPressed,
  }) {
    final colors = context.appColors;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onPressed,
        child: Container(
          width: 36,
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: colors.surfaceMuted,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: colors.border),
          ),
          child: Icon(icon, size: 19, color: colors.textSecondary),
        ),
      ),
    );
  }

  Widget _buildBody() {
    final responsive = context.responsive;

    if (responsive.isMobile) {
      return _buildResponsiveLayout();
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        // The stacked tablet layout needs enough vertical room for the pinned
        // payment footer. On shorter windows keep the cart beside products.
        if (responsive.isTablet && constraints.maxHeight >= 760) {
          return _buildResponsiveLayout();
        }
        return _buildDesktopLayout();
      },
    );
  }

  Widget _buildDesktopLayout() {
    final responsive = context.responsive;
    return Row(
      children: [
        // Left side - Products and Categories
        Expanded(
          flex: responsive.productListFlex,
          child: _buildProductSection(),
        ),
        // Right side - Cart and Payment
        Expanded(
          flex: responsive.cartFlex,
          child: _buildCartSection(),
        ),
      ],
    );
  }

  Widget _buildResponsiveLayout() => Column(
        children: [
          _buildCategoriesAndSearch(),
          Expanded(
            flex: 3,
            child: _buildProductsGrid(),
          ),
          const Divider(height: 2),
          Flexible(
            flex: 2,
            child: _buildCartSection(),
          ),
        ],
      );

  Widget _buildProductSection() {
    final colors = context.appColors;
    return Container(
      color: colors.canvas,
      child: Column(
        children: [
          // Categories and Search
          _buildCategoriesAndSearch(),
          // Products Grid
          Expanded(
            child: _buildProductsGrid(),
          ),
          // Bottom Held Bills strip (matching reference T1 / T2 / T3 bar)
          _buildHeldBillsStrip(),
        ],
      ),
    );
  }

  Widget _buildHeldBillsStrip() => Consumer<SalesProvider>(
        builder: (context, salesProvider, _) {
          final bills = salesProvider.heldBills;
          if (bills.isEmpty) return const SizedBox.shrink();
          final colors = context.appColors;
          return Container(
            height: 68,
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
            decoration: BoxDecoration(
              color: colors.canvas,
              border: Border(top: BorderSide(color: colors.border)),
            ),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: bills.length,
              separatorBuilder: (_, __) => const SizedBox(width: 12),
              itemBuilder: (context, index) {
                final bill = bills[index];
                return InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () {
                    context.read<SalesProvider>().resumeBill(bill);
                    _showSnackBar('Held bill resumed', isSuccess: true);
                  },
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(8, 6, 16, 6),
                    decoration: BoxDecoration(
                      color: colors.surface,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: colors.border),
                      boxShadow: colors.cardShadow,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: colors.accent,
                            shape: BoxShape.circle,
                          ),
                          child: Text(
                            'H${index + 1}',
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 12.5,
                              color: colors.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  bill.customerName ?? 'Bill ${index + 1}',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: colors.textPrimary,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 1.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: colors.primarySoft,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    'Held',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: colors.onPrimarySoft,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            Text(
                              '${bill.items.length} item${bill.items.length == 1 ? '' : 's'}  ·  Rs. ${bill.total.toStringAsFixed(0)}',
                              style: TextStyle(
                                fontSize: 11,
                                color: colors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          );
        },
      );

  Widget _buildProductsGrid() => Consumer<ProductProvider>(
        builder: (context, provider, _) {
          final products = provider.products;
          final colors = context.appColors;

          if (products.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      color: colors.primarySoft,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.inventory_2_outlined,
                      size: 30,
                      color: colors.onPrimarySoft,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'No products found',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: colors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Try another category or clear your search.',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: colors.textSecondary,
                    ),
                  ),
                ],
              ),
            );
          }

          return GridView.builder(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: context.responsive.productGridColumns,
              childAspectRatio: 0.78,
              crossAxisSpacing: 14,
              mainAxisSpacing: 14,
            ),
            itemCount: products.length,
            itemBuilder: (context, index) => _buildProductCard(products[index]),
          );
        },
      );

  IconData _iconForCategory(String name) {
    final n = name.toLowerCase();
    if (n == 'all') return Icons.grid_view_rounded;
    if (n.contains('drink') || n.contains('beverag') || n.contains('juice') || n.contains('tea') || n.contains('coffee')) {
      return Icons.local_cafe_outlined;
    }
    if (n.contains('milk') || n.contains('dairy') || n.contains('egg') || n.contains('butter') || n.contains('cheese')) {
      return Icons.egg_outlined;
    }
    if (n.contains('bread') || n.contains('baker') || n.contains('cake') || n.contains('biscuit')) {
      return Icons.bakery_dining_outlined;
    }
    if (n.contains('veg') || n.contains('fruit') || n.contains('produce') || n.contains('fresh')) {
      return Icons.eco_outlined;
    }
    if (n.contains('snack') || n.contains('chip') || n.contains('sweet') || n.contains('choc') || n.contains('candy')) {
      return Icons.cookie_outlined;
    }
    if (n.contains('rice') || n.contains('grain') || n.contains('flour') || n.contains('spice') || n.contains('grocer')) {
      return Icons.shopping_basket_outlined;
    }
    if (n.contains('meat') || n.contains('fish') || n.contains('chicken') || n.contains('sea')) {
      return Icons.set_meal_outlined;
    }
    if (n.contains('clean') || n.contains('soap') || n.contains('wash') || n.contains('deterg') || n.contains('home')) {
      return Icons.cleaning_services_outlined;
    }
    if (n.contains('care') || n.contains('soap') || n.contains('cosmet') || n.contains('beauty') || n.contains('baby')) {
      return Icons.spa_outlined;
    }
    if (n.contains('froz') || n.contains('ice')) {
      return Icons.ac_unit_rounded;
    }
    if (n.contains('oil') || n.contains('sauce') || n.contains('can')) {
      return Icons.kitchen_outlined;
    }
    if (n.contains('reload') || n.contains('sim') || n.contains('card')) {
      return Icons.sim_card_outlined;
    }
    return Icons.category_outlined;
  }

  Widget _buildCategoriesAndSearch() {
    final colors = context.appColors;
    return Container(
      color: colors.canvas,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Top search bar row matching the reference design
          Row(
            children: [
              Expanded(
                child: Container(
                  height: 46,
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: colors.border),
                    boxShadow: colors.cardShadow,
                  ),
                  child: TextField(
                    controller: _searchController,
                    focusNode: _searchFocus,
                    autofocus: true,
                    textInputAction: TextInputAction.done,
                    onSubmitted: _handleBarcodeScan,
                    style: TextStyle(
                      fontSize: 13.5,
                      color: colors.textPrimary,
                    ),
                    decoration: InputDecoration(
                      hintText: 'Search product or scan barcode...',
                      hintStyle: TextStyle(
                        fontSize: 13.5,
                        color: colors.textTertiary,
                      ),
                      prefixIcon: Icon(
                        Icons.search_rounded,
                        color: colors.textSecondary,
                        size: 20,
                      ),
                      suffixIcon: _searchController.text.isNotEmpty
                          ? IconButton(
                              icon: Icon(Icons.close_rounded,
                                  size: 18, color: colors.textSecondary),
                              onPressed: () {
                                _searchController.clear();
                                _filterProducts();
                              },
                            )
                          : Icon(
                              Icons.qr_code_scanner_rounded,
                              size: 19,
                              color: colors.textTertiary,
                            ),
                      filled: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(
                        vertical: 13,
                        horizontal: 14,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              // Quick reload pill button (kept above categories for 1-tap access)
              Tooltip(
                message: 'Top up a phone — the amount is added to this bill',
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: _openReloadDialog,
                  child: Container(
                    height: 46,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: colors.surface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: colors.border),
                      boxShadow: colors.cardShadow,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.sim_card_outlined,
                          size: 18,
                          color: colors.primary,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          'Reload',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: colors.textPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: "Show today's reload sales",
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: _openReloadHistoryDialog,
                  child: Container(
                    width: 46,
                    height: 46,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: colors.surface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: colors.border),
                      boxShadow: colors.cardShadow,
                    ),
                    child: Icon(
                      Icons.history_rounded,
                      size: 20,
                      color: colors.textSecondary,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          // Tall horizontal supermarket category cards matching reference UI
          SizedBox(
            height: 88,
            child: Consumer2<CategoryProvider, ProductProvider>(
              builder: (context, categoryProvider, productProvider, _) {
                final allProducts = productProvider.allProducts;
                final categories = [
                  {
                    'id': 'All',
                    'name': 'All',
                    'count': allProducts.length,
                  },
                  ...categoryProvider.categories.map((c) => {
                        'id': c.id,
                        'name': c.name,
                        'count': allProducts
                            .where((p) => p.categoryId == c.id)
                            .length,
                      }),
                ];

                return ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: categories.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 10),
                  itemBuilder: (context, index) {
                    final category = categories[index];
                    final categoryId = category['id']! as String;
                    final categoryName = category['name']! as String;
                    final count = category['count']! as int;
                    final isSelected = _selectedCategory == categoryId ||
                        (_selectedCategory == null && categoryId == 'All');

                    return InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () {
                        setState(() {
                          _selectedCategory = categoryId != 'All'
                              ? categoryId
                              : null;
                        });
                        context
                            .read<ProductProvider>()
                            .filterByCategory(categoryId);
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        width: 104,
                        padding: const EdgeInsets.all(11),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? colors.primarySoft
                              : colors.surface,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: isSelected
                                ? colors.primary.withValues(alpha: 0.35)
                                : colors.border,
                          ),
                          boxShadow: isSelected ? null : colors.cardShadow,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Icon(
                              _iconForCategory(categoryName),
                              size: 23,
                              color: isSelected
                                  ? colors.onPrimarySoft
                                  : colors.primary,
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  categoryName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: isSelected
                                        ? colors.onPrimarySoft
                                        : colors.textPrimary,
                                  ),
                                ),
                                Text(
                                  '$count item${count == 1 ? '' : 's'}',
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: isSelected
                                        ? colors.onPrimarySoft
                                            .withValues(alpha: 0.8)
                                        : colors.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// Opens the quick reload till from the POS quick-action row (above the
  /// categories).
  ///
  /// The chosen reload is added to the CURRENT BILL as its own line, so it
  /// counts in the total, amount received and balance like any other item. The
  /// value itself is only taken out of the reload ledger when the bill is
  /// completed (see [DatabaseService.completeSale]) — so removing the line, or
  /// backing out, never leaves the ledger short. Stock is never touched.
  ///
  /// The ledger is refreshed first so a batch the admin bought on the other PC
  /// a moment ago is already available here.
  Future<void> _openReloadDialog() async {
    final provider = context.read<ReloadCardProvider>();
    try {
      await provider.loadCards();
    } catch (_) {
      // Fall through: a stale ledger is still better than no dialog.
    }
    if (!mounted) return;

    // The dialog always lists Airtel, Mobitel and Dialog — even when one has no
    // reload left — so a network can never silently disappear from the till.
    // It shows the balance and says which network needs stock.

    // Value already on this bill counts against the batch, so the cashier can
    // never oversell the same batch across two bill lines.
    final reserved = _salesProvider.reloadReservedByBatch;
    final selection = await ReloadSellDialog.show(
      context,
      provider,
      reserved: reserved,
    );
    if (!mounted || selection == null) return;

    final symbol = context.read<SettingsProvider>().settings.currencySymbol;
    final phone = selection.customerPhone;
    final label = 'Reload $symbol${selection.amount.toStringAsFixed(2)}'
        '${phone != null && phone.isNotEmpty ? ' · $phone' : ''}';

    await context.read<SalesProvider>().addReloadToCart(
          label: label,
          batchId: selection.batchId,
          amount: selection.amount,
          cost: selection.cost,
          supplier: selection.supplier,
          cardNumber: selection.cardNumber,
          customerName: selection.customerName ?? '',
          customerPhone: selection.customerPhone ?? '',
          note: selection.note,
        );
    await SoundService.playBeep();
    _showSnackBar(
      'Reload $symbol${selection.amount.toStringAsFixed(2)} added to bill',
      isSuccess: true,
    );
    // Put the cashier back on the scan box, ready for the next customer.
    _focusBarcode();
  }

  /// Shows the reload ledger — the whole history of reload bought and sold,
  /// including top-ups that were rung up on a bill — right from the POS, so a
  /// cashier can answer "what did I reload?" without leaving the till.
  Future<void> _openReloadHistoryDialog() async {
    final colors = context.appColors;
    final provider = context.read<ReloadCardProvider>();
    try {
      await provider.loadCards();
    } catch (_) {
      // Show whatever we already have.
    }
    if (!mounted) return;

    final symbol = context.read<SettingsProvider>().settings.currencySymbol;
    final cards = provider.cards;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Row(
          children: [
            Icon(Icons.history),
            SizedBox(width: 10),
            Text('Reload History'),
          ],
        ),
        content: SizedBox(
          width: 620,
          height: 460,
          child: cards.isEmpty
              ? const Center(child: Text('No reload records yet.'))
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: _reloadHistoryStat(
                            'Bought',
                            '$symbol ${provider.totalBoughtValue.toStringAsFixed(2)}',
                            colors.primary,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: _reloadHistoryStat(
                            'Sold',
                            '$symbol ${provider.totalSoldValue.toStringAsFixed(2)}',
                            colors.warning,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: _reloadHistoryStat(
                            'Remaining',
                            '$symbol ${provider.remainingValue.toStringAsFixed(2)}',
                            colors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.builder(
                        itemCount: cards.length,
                        itemBuilder: (context, index) {
                          final card = cards[index];
                          final isSold = card.status == 'sold';
                          final when = card.usedAt;
                          final who = (card.customerName ?? '').trim();
                          final phone = (card.customerPhone ?? '').trim();
                          final whoLabel = [
                            if (who.isNotEmpty) who,
                            if (phone.isNotEmpty) phone,
                          ].join(' · ');
                          return ListTile(
                            dense: true,
                            leading: Icon(
                              isSold ? Icons.sell_outlined : Icons.add_card,
                              color: isSold ? colors.warning : colors.primary,
                            ),
                            title: Text(
                              '${isSold ? 'Sold' : 'Bought'}  ·  '
                              '$symbol ${card.value.toStringAsFixed(2)}',
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            subtitle: Text(
                              [
                                _formatDateTime(when),
                                if (card.supplier.isNotEmpty) card.supplier,
                                if (whoLabel.isNotEmpty) whoLabel,
                                if ((card.notes ?? '').isNotEmpty) card.notes!,
                              ].join('  ·  '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: isSold
                                ? Text(
                                    'Profit $symbol '
                                    '${(card.value - card.cost).toStringAsFixed(2)}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: colors.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  )
                                : null,
                          );
                        },
                      ),
                    ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _reloadHistoryStat(String label, String value, Color color) {
    final colors = context.appColors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withOpacity(0.08),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: 12, color: colors.textSecondary),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  String _formatDateTime(DateTime d) {
    final local = d.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  Future<void> _addProductToCart(dynamic product) async {
    if (product.quantity <= 0) {
      SoundService.playError();
      _showSnackBar('${product.name} is out of stock');
      return;
    }

    // Hard stop on expired stock: if the newest lot has already passed its
    // expiry, nothing on the shelf is safe to sell. Clear it with Wastage.
    final prodProvider = context.read<ProductProvider>();
    final latestExpiry = prodProvider.latestExpiryFor(product.id) ??
        (product.expiryDate as DateTime?);
    if (latestExpiry != null && latestExpiry.isBefore(DateTime.now())) {
      SoundService.playError();
      _showSnackBar(
        '${product.name} has expired — record it in Wastage before selling',
      );
      return;
    }

    // Weighed products (anything priced per kg) are priced per kg, so the
    // cashier keys the weight instead of getting a fixed quantity of 1.
    double quantity = 1;
    bool loose = false;
    if (product.soldByWeight == true) {
      final weight = await _promptWeight(product);
      if (weight == null) return; // cashier cancelled
      quantity = weight;
    } else if (product.isBreakBulk) {
      // Only the box is barcoded, so ask whether this is a whole box or single
      // pieces taken from it.
      final choice = await _promptBoxOrSingle(product);
      if (choice == null) return; // cashier cancelled
      loose = choice;
    }

    await context
        .read<SalesProvider>()
        .addToCart(product, quantity: quantity, loose: loose);
    SoundService.playBeep();
    _showSnackBar('${product.name} added to cart', isSuccess: true);

    // Clear the search box after a product tapped from the filtered results so
    // the full grid returns and the next item starts from a clean search.
    if (_searchController.text.isNotEmpty) {
      _resetSearchBox();
    }
  }

  /// Big touch-friendly weight/quantity keypad for per-kg products.
  /// Returns the chosen weight in kg, or null when cancelled.
  Future<double?> _promptWeight(dynamic product) async {
    final colors = context.appColors;
    final controller = TextEditingController();
    return showDialog<double>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text('${product.name} (per kg)'),
        content: SizedBox(
          width: 340,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: controller,
                autofocus: true,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                style:
                    const TextStyle(fontSize: 32, fontWeight: FontWeight.bold),
                textAlign: TextAlign.center,
                decoration: const InputDecoration(
                  labelText: 'Weight (kg)',
                  hintText: 'e.g. 0.500',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) {
                  final w = double.tryParse(controller.text.trim());
                  if (w != null && w > 0) Navigator.pop(context, w);
                },
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  for (final w in [0.1, 0.25, 0.5, 0.75, 1.0, 2.0, 5.0])
                    OutlinedButton(
                      onPressed: () => Navigator.pop(context, w),
                      child: Text('${w % 1 == 0 ? w.toInt() : w} kg'),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                'Stock: ${MoneyCalculator.formatQty(product.quantity, byWeight: true)} kg  ·  Rs. ${product.sellingPrice.toStringAsFixed(2)}/kg',
                style: TextStyle(color: colors.textSecondary, fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: colors.primary),
            onPressed: () {
              final w = double.tryParse(controller.text.trim());
              if (w != null && w > 0) {
                Navigator.pop(context, w);
              }
            },
            child: const Text('Add'),
          ),
        ],
      ),
    );
  }

  /// Asks whether a break-bulk product (one whose only barcode is on the box)
  /// is being sold as a whole box or as single pieces taken from it. Returns
  /// `false` for a whole box, `true` for single pieces, or null when cancelled.
  Future<bool?> _promptBoxOrSingle(Product product) {
    final colors = context.appColors;
    final symbol = context.read<SettingsProvider>().settings.currencySymbol;
    final perBox = product.sellingPrice;
    final perPiece = product.loosePrice;
    final boxesAvailable = product.quantity.floor();
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(product.name),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Stock: ${product.stockLabel(product.quantity)}',
              style: TextStyle(color: colors.textSecondary, fontSize: 12),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: _boxOrSingleButton(
                    title: 'Whole box',
                    subtitle: '$symbol ${perBox.toStringAsFixed(2)}'
                        '  ·  ${product.piecesPerBox} pcs',
                    icon: Icons.inventory_2_outlined,
                    onTap: boxesAvailable >= 1
                        ? () => Navigator.pop(context, false)
                        : null,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _boxOrSingleButton(
                    title: 'Single piece',
                    subtitle: '$symbol ${perPiece.toStringAsFixed(2)} / pc',
                    icon: Icons.local_mall_outlined,
                    onTap: () => Navigator.pop(context, true),
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  /// Quick "add a bag to the bill" action.
  ///
  /// The picker reads the bags defined in the **Shopping Bags** section live,
  /// so a bundle the owner stocked there can be sold from the counter in one
  /// tap: the customer is charged on the bill and the bundle stock plus the
  /// "sold to customers" count move automatically inside
  /// [DatabaseService.completeSale].
  ///
  /// The plain price charges (Rs 3 / 5 / 10 / 20 / 30 / 50 / 100 / 150) stay
  /// underneath for the little bags a customer pays for — money on the bill
  /// only, no stock anywhere.
  Future<void> _showBagDialog() async {
    final colors = context.appColors;
    const tiers = <double>[3, 5, 10, 20, 30, 50, 100, 150];
    var selectedTier = tiers.first;
    ShoppingBag? selectedBag;
    var qty = 1.0;
    final symbol = context.read<SettingsProvider>().settings.currencySymbol;

    // Live from the Shopping Bags section — never a stale copy.
    var bags = <ShoppingBag>[];
    try {
      bags = await DatabaseService().getShoppingBags();
    } catch (_) {
      // A failed read must never block the counter: the price charges below
      // still work.
    }
    if (!mounted) return;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final bag = selectedBag;
          final unitPrice = bag?.price ?? selectedTier;
          final short = bag != null && bag.quantity < qty;
          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            title: Row(
              children: [
                Icon(Icons.shopping_bag, color: colors.primary),
                SizedBox(width: 8),
                Text('Shopping Bag — Add to Bill'),
              ],
            ),
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (bags.isNotEmpty) ...[
                    Text(
                      'From Shopping Bags — bundle stock is taken '
                      'automatically. A barcoded bundle can also just be '
                      'scanned at the till.',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: Colors.grey.shade700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final b in bags)
                          ChoiceChip(
                            selected: bag?.id == b.id,
                            onSelected: (_) => setDialogState(() {
                              selectedBag = b;
                            }),
                            label: Text(
                              '${b.label} · '
                              '$symbol ${b.price.toStringAsFixed(0)}'
                              '${b.quantity > 0 ? ' · ${fmtQty(b.quantity)} left' : ' · out of stock'}'
                              '${b.barcode.isEmpty ? '' : ' · ${b.barcode}'}',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    const Divider(height: 1),
                    const SizedBox(height: 12),
                  ],
                  Text(
                    'Bag charge on the bill (no stock taken)',
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final price in tiers)
                        ChoiceChip(
                          selected: bag == null && selectedTier == price,
                          onSelected: (_) => setDialogState(() {
                            selectedBag = null;
                            selectedTier = price;
                          }),
                          label: Text(
                            '$symbol ${price.toStringAsFixed(0)}',
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton.outlined(
                        onPressed: qty > 1
                            ? () => setDialogState(() => qty -= 1)
                            : null,
                        icon: const Icon(Icons.remove, size: 18),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        child: Text(
                          fmtQty(qty),
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      IconButton.outlined(
                        onPressed: () => setDialogState(() => qty += 1),
                        icon: const Icon(Icons.add, size: 18),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        '$symbol ${(unitPrice * qty).toStringAsFixed(2)}',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: colors.primary,
                        ),
                      ),
                    ],
                  ),
                  if (short)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        'Only ${fmtQty(bag.quantity)} bundles on the shelf — '
                        'that is all that will be taken.',
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: PosAppTheme.warningOrange,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Not needed'),
              ),
              ElevatedButton.icon(
                onPressed: () async {
                  final b = selectedBag;
                  await context.read<SalesProvider>().addBagChargeToCart(
                        price: unitPrice,
                        quantity: qty,
                        label: b?.label,
                        bagId: b?.id,
                        bagCost: b?.buyingPrice ?? 0,
                      );
                  await SoundService.playBeep();
                  if (mounted) Navigator.pop(dialogContext);
                },
                icon: const Icon(Icons.add_shopping_cart, size: 18),
                label: const Text('Add to Bill'),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Records bags taken for the shop's own use (packing groceries) straight
  /// from the till.
  ///
  /// No money goes on a bill — it only takes bundles out of the Shopping Bags
  /// stock and increments the "used in the shop" count that the Shopping Bags
  /// screen and the profit & loss report are built from, so nobody has to walk
  /// to the admin screen mid-shift.
  Future<void> _showBagUseDialog() async {
    var bags = <ShoppingBag>[];
    try {
      bags = await DatabaseService().getShoppingBags();
    } catch (_) {
      // Fall through to the empty-bag message below.
    }
    if (!mounted) return;

    if (bags.isEmpty) {
      _showSnackBar(
          'No bags stocked yet — add them in the Shopping Bags section first');
      return;
    }

    var selected =
        bags.firstWhere((b) => b.quantity > 0, orElse: () => bags.first);
    var qty = 1.0;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final short = selected.quantity < qty;
          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            title: const Row(
              children: [
                Icon(Icons.shopping_bag_outlined,
                    color: PosAppTheme.warningOrange),
                SizedBox(width: 8),
                Text('Bags used in the shop'),
              ],
            ),
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Takes bundles out of stock and counts them as used in the '
                    'shop — no money goes on a bill.',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.grey.shade600,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final b in bags)
                        ChoiceChip(
                          selected: selected.id == b.id,
                          onSelected: b.quantity <= 0
                              ? null
                              : (_) => setDialogState(() => selected = b),
                          label: Text(
                            '${b.label} · ${fmtQty(b.quantity)} left',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton.outlined(
                        onPressed: qty > 1
                            ? () => setDialogState(() => qty -= 1)
                            : null,
                        icon: const Icon(Icons.remove, size: 18),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        child: Text(
                          fmtQty(qty),
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      IconButton.outlined(
                        onPressed: () => setDialogState(() => qty += 1),
                        icon: const Icon(Icons.add, size: 18),
                      ),
                    ],
                  ),
                  if (short)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        'Only ${fmtQty(selected.quantity)} bundles on the '
                        'shelf.',
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: PosAppTheme.warningOrange,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
              ElevatedButton.icon(
                onPressed: () async {
                  final ok = await DatabaseService().recordShoppingBagMovement(
                    bagId: selected.id,
                    quantity: -qty,
                    type: 'shop_use',
                  );
                  if (ok) SupabaseSyncService.instance.notifyDataChanged();
                  await SoundService.playBeep();
                  if (mounted) Navigator.pop(dialogContext);
                  if (!mounted) return;
                  _showSnackBar(
                    ok
                        ? '${fmtQty(qty)} × ${selected.label} taken for '
                            'shop use'
                        : 'Not enough bundles in stock',
                    isSuccess: ok,
                  );
                },
                icon: const Icon(Icons.remove_shopping_cart, size: 18),
                label: const Text('Take from stock'),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _boxOrSingleButton({
    required String title,
    required String subtitle,
    required IconData icon,
    VoidCallback? onTap,
  }) {
    final colors = context.appColors;
    final enabled = onTap != null;
    final colour = enabled ? colors.primary : colors.textSecondary;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 8),
        decoration: BoxDecoration(
          border: Border.all(color: colour, width: 1.5),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          children: [
            Icon(icon, color: colour, size: 28),
            const SizedBox(height: 8),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                  color: enabled ? null : colors.textSecondary),
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.textSecondary, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showProductPreviewDialog(dynamic product) async {
    final colors = context.appColors;
    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        contentPadding: EdgeInsets.zero,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Product Image Header
            Container(
              height: 250,
              width: 400,
              decoration: BoxDecoration(
                color: colors.primarySoft,
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(16)),
              ),
              child: ClipRRect(
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(16)),
                child: ProductImage(
                  path: product.imagePath,
                  fit: BoxFit.cover,
                  cacheWidth: 800,
                  placeholderIcon: Icons.image,
                  placeholderColor: colors.primary,
                  placeholderSize: 80,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    product.name,
                    style: const TextStyle(
                        fontSize: 24, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Category: ${product.categoryName ?? "N/A"}',
                    style: TextStyle(color: colors.textSecondary),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Rs. ${product.sellingPrice.toStringAsFixed(2)}',
                        style: TextStyle(
                          fontSize: 28,
                          fontWeight: FontWeight.w900,
                          color: colors.primary,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 6),
                        decoration: BoxDecoration(
                          color: product.quantity > 0
                              ? colors.successSoft
                              : colors.dangerSoft,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          'Stock: ${product.soldByWeight ? '${MoneyCalculator.formatQty(product.quantity, byWeight: true)} kg' : product.stockLabel(product.quantity)}',
                          style: TextStyle(
                            color: product.quantity > 0
                                ? colors.success
                                : colors.danger,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: colors.primary,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: product.quantity > 0
                          ? () async {
                              Navigator.pop(context);
                              await _addProductToCart(product);
                            }
                          : null,
                      child: const Text(
                        'ADD TO CART',
                        style: TextStyle(
                            fontSize: 18, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProductCard(dynamic product) {
    final colors = context.appColors;
    final responsive = context.responsive;
    final isAvailable = product.quantity > 0;
    final prodProvider = context.read<ProductProvider>();
    final nextExpiry = prodProvider.soonestExpiryFor(product.id) ??
        (product.expiryDate as DateTime?);
    final latestExpiry = prodProvider.latestExpiryFor(product.id) ??
        (product.expiryDate as DateTime?);
    final now = DateTime.now();
    final isExpired = latestExpiry != null && latestExpiry.isBefore(now);
    final daysUntil = nextExpiry?.difference(now).inDays;
    final isExpiringSoon =
        !isExpired && daysUntil != null && daysUntil >= 0 && daysUntil <= 7;

    return Consumer<SalesProvider>(
      builder: (context, salesProvider, _) {
        // Match the standard cart line (non-reload, non-loose, non-box) so the
        // card shows the live emerald border & (- qty +) stepper like the ref UI.
        dynamic inCartLine;
        for (final item in salesProvider.cartItems) {
          if (item.product.id == product.id &&
              item.isReload != true &&
              item.loose != true &&
              item.isBox != true) {
            inCartLine = item;
            break;
          }
        }
        final isInCart = inCartLine != null;

        return GestureDetector(
          onTap: () => _addProductToCart(product),
          onLongPress: () => _showProductPreviewDialog(product),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: isExpired
                  ? colors.dangerSoft
                  : colors.surface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: isInCart
                    ? colors.primary
                    : (isExpired
                        ? colors.danger.withValues(alpha: 0.45)
                        : (isExpiringSoon
                            ? colors.accent
                            : colors.border)),
                width: isInCart ? 1.6 : 1,
              ),
              boxShadow: colors.cardShadow,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Product Image with rounded corners & optional promo/expiry pill
                Expanded(
                  flex: 5,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Container(
                          color: isAvailable
                              ? colors.surfaceMuted
                              : colors.surfaceSunken,
                          child: ProductImage(
                            path: product.imagePath,
                            fit: BoxFit.cover,
                            width: double.infinity,
                            cacheWidth: 400,
                            placeholderIcon: Icons.shopping_bag_outlined,
                            placeholderColor: isAvailable
                                ? colors.primary.withValues(alpha: 0.65)
                                : colors.textTertiary,
                            placeholderSize: 34,
                          ),
                        ),
                        if (isExpired)
                          Container(
                            color: colors.danger.withValues(alpha: 0.6),
                            alignment: Alignment.center,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: colors.danger,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: const Text(
                                'EXPIRED',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800,
                                  fontSize: 10.5,
                                  letterSpacing: 0.6,
                                ),
                              ),
                            ),
                          )
                        else if (!isAvailable)
                          Container(
                            color: colors.overlayScrim,
                            alignment: Alignment.center,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: colors.textPrimary,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: const Text(
                                'OUT OF STOCK',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800,
                                  fontSize: 10,
                                  letterSpacing: 0.5,
                                ),
                              ),
                            ),
                          )
                        else if (isExpiringSoon)
                          Positioned(
                            top: 8,
                            left: 8,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: colors.accent,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                'Exp: ${daysUntil}d',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w800,
                                  color: colors.textPrimary,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                // Product Name
                Text(
                  product.name,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                    height: 1.25,
                    color: isExpired ? colors.danger : colors.textPrimary,
                    decoration:
                        isExpired ? TextDecoration.lineThrough : null,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const Spacer(),
                // Price on left + compact stock badge on right
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        'Rs. ${product.sellingPrice.toStringAsFixed(2)}'
                        '${product.soldByWeight ? '/kg' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.primary,
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      isAvailable
                          ? (product.soldByWeight
                              ? '${MoneyCalculator.formatQty(product.quantity, byWeight: true)}kg'
                              : product.stockLabel(product.quantity))
                          : '0',
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: isAvailable
                            ? colors.textTertiary
                            : colors.danger,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                // Soft mint "Add to Cart" button OR green (- qty +) stepper
                if (isInCart)
                  Container(
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    decoration: BoxDecoration(
                      color: colors.surface,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: colors.primary.withValues(alpha: 0.2),
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _circleStepButton(
                          icon: Icons.remove_rounded,
                          color: colors.primary,
                          onTap: () {
                            final step =
                                product.soldByWeight == true ? 0.25 : 1.0;
                            final next = inCartLine.quantity - step;
                            if (next > 0) {
                              context
                                  .read<SalesProvider>()
                                  .updateCartItemQuantity(
                                    inCartLine.id,
                                    next,
                                  );
                            } else {
                              context
                                  .read<SalesProvider>()
                                  .removeFromCart(inCartLine.id);
                            }
                          },
                        ),
                        Expanded(
                          child: Text(
                            product.soldByWeight == true
                                ? MoneyCalculator.formatQty(
                                    inCartLine.quantity,
                                    byWeight: true,
                                  )
                                : MoneyCalculator.formatQty(
                                    inCartLine.quantity,
                                  ),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: colors.textPrimary,
                            ),
                          ),
                        ),
                        _circleStepButton(
                          icon: Icons.add_rounded,
                          color: colors.primary,
                          onTap: () {
                            final step =
                                product.soldByWeight == true ? 0.25 : 1.0;
                            context
                                .read<SalesProvider>()
                                .updateCartItemQuantity(
                                  inCartLine.id,
                                  inCartLine.quantity + step,
                                );
                          },
                        ),
                      ],
                    ),
                  )
                else
                  SizedBox(
                    width: double.infinity,
                    height: 34,
                    child: Material(
                      color: isAvailable && !isExpired
                          ? colors.primarySoft
                          : colors.surfaceSunken,
                      borderRadius: BorderRadius.circular(10),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => _addProductToCart(product),
                        child: Center(
                          child: Text(
                            isExpired
                                ? 'Expired'
                                : (!isAvailable ? 'Out of Stock' : 'Add to Cart'),
                            style: TextStyle(
                              fontSize: responsive.bodySmall,
                              fontWeight: FontWeight.w700,
                              color: isAvailable && !isExpired
                                  ? colors.onPrimarySoft
                                  : colors.textTertiary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _circleStepButton({
    required IconData icon,
    required Color color,
    required VoidCallback onTap,
  }) =>
      Material(
        color: color,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 26,
            height: 26,
            child: Icon(icon, color: Colors.white, size: 16),
          ),
        ),
      );

  Widget _buildCartSection() {
    final colors = context.appColors;
    return Container(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(
          left: BorderSide(color: colors.border),
        ),
      ),
      child: Column(
        children: [
          // ── Crisp White Bill Header (reference style) ──
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 16, 10),
            child: Consumer2<SalesProvider, CustomerProvider>(
              builder: (context, salesProvider, custProv, _) {
                String customerLabel = 'Walk-in Customer';
                if (_selectedCustomerId != null) {
                  for (final c in custProv.customers) {
                    if (c.id == _selectedCustomerId) {
                      customerLabel = c.name;
                      break;
                    }
                  }
                }
                return Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Current Bill',
                            style: TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.w800,
                              color: colors.textPrimary,
                              letterSpacing: -0.3,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            '$customerLabel  ·  ${salesProvider.cartItems.length} item${salesProvider.cartItems.length == 1 ? '' : 's'}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.textSecondary,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Tooltip(
                      message: 'Reload history',
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: _openReloadHistoryDialog,
                        child: Container(
                          width: 38,
                          height: 38,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: colors.surfaceMuted,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: colors.border),
                          ),
                          child: Icon(
                            Icons.history_rounded,
                            size: 19,
                            color: colors.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          // ── Segmented Supermarket Quick Actions (Bag / Bag Use / Reload) ──
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: colors.surfaceMuted,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: colors.border),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: _cartModePill(
                      icon: Icons.shopping_bag_rounded,
                      label: 'Bag',
                      tooltip: 'Add a shopping bag to the bill',
                      onTap: _showBagDialog,
                      active: true,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: _cartModePill(
                      icon: Icons.shopping_bag_outlined,
                      label: 'Bag Use',
                      tooltip: 'Bags taken for shop use (no bill)',
                      onTap: _showBagUseDialog,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: _cartModePill(
                      icon: Icons.sim_card_outlined,
                      label: 'Reload',
                      tooltip: 'Add a mobile reload to this bill',
                      onTap: _openReloadDialog,
                    ),
                  ),
                ],
              ),
            ),
          ),
          // ── Cart Items (scrollable list fills remaining space) ──
          Expanded(
            child: _buildCartItems(),
          ),
          // ── Payment Panel (sized cleanly so Discount & Payment never clip) ──
          _buildPaymentSection(),
        ],
      ),
    );
  }

  Widget _cartModePill({
    required IconData icon,
    required String label,
    required String tooltip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final colors = context.appColors;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? colors.primarySoft : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 14,
                color: active ? colors.onPrimarySoft : colors.textSecondary,
              ),
              const SizedBox(width: 5),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: active ? colors.onPrimarySoft : colors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCartItems() => Consumer<SalesProvider>(
        builder: (context, salesProvider, _) {
          final colors = context.appColors;
          if (salesProvider.cartItems.isEmpty) {
            return LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxHeight < 110) {
                  return Center(
                    child: Text(
                      'Cart is Empty',
                      style: TextStyle(
                        fontSize: context.responsive.bodySmall,
                        color: colors.textSecondary,
                      ),
                    ),
                  );
                }

                return Center(
                  child: SingleChildScrollView(
                    child: Padding(
                      padding: EdgeInsets.all(context.responsive.paddingLarge),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.shopping_cart_outlined,
                            size: context.responsive.iconLarge,
                            color: colors.textSecondary,
                          ),
                          SizedBox(height: context.responsive.paddingMedium),
                          Text(
                            'Cart is Empty',
                            style: TextStyle(
                              fontSize: context.responsive.bodyMedium,
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            );
          }

          final items = salesProvider.displayCartItems;
          return ListView.builder(
            controller: _cartScroll,
            padding: EdgeInsets.all(context.responsive.paddingSmall),
            itemCount: items.length,
            itemBuilder: (context, index) => KeyedSubtree(
              // Keyed by line so a re-scan that moves a line to the top reuses
              // the right tile instead of repainting every row.
              key: ValueKey(items[index].id),
              child: _buildCartItemTile(items[index], context),
            ),
          );
        },
      );

  Widget _buildCartItemTile(dynamic cartItem, BuildContext context) {
    final colors = context.appColors;
    final responsive = context.responsive;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        children: [
          // Rounded thumbnail matching the reference order list
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: colors.surfaceMuted,
              borderRadius: BorderRadius.circular(10),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: ProductImage(
                path: cartItem.product.imagePath,
                fit: BoxFit.cover,
                width: 48,
                height: 48,
                cacheWidth: 96,
                placeholderIcon: Icons.shopping_bag_outlined,
                placeholderColor: colors.primary.withValues(alpha: 0.6),
                placeholderSize: 22,
              ),
            ),
          ),
          const SizedBox(width: 10),
          // Name + price / qty row
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  cartItem.product.name,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 12.5,
                    color: colors.textPrimary,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        'Rs. ${cartItem.unitPrice.toStringAsFixed(2)}'
                        '${cartItem.product.soldByWeight ? '/kg' : cartItem.loose ? '/pc' : cartItem.isBox ? '/box' : ''}',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: colors.textSecondary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '${_cartLineQtyLabel(cartItem)}×',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: colors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          // Quantity stepper & line total
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Rs. ${cartItem.total.toStringAsFixed(2)}',
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 12.5,
                  color: colors.primary,
                ),
              ),
              const SizedBox(height: 4),
              if (cartItem.isReload == true)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: colors.primarySoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    'Reload',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: colors.onPrimarySoft,
                    ),
                  ),
                )
              else
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _compactCartQtyButton(
                      context,
                      Icons.remove_rounded,
                      () {
                        final step =
                            cartItem.product.soldByWeight ? 0.25 : 1.0;
                        if (cartItem.quantity - step > 0) {
                          context.read<SalesProvider>().updateCartItemQuantity(
                                cartItem.id,
                                cartItem.quantity - step,
                              );
                        } else {
                          context
                              .read<SalesProvider>()
                              .removeFromCart(cartItem.id);
                        }
                      },
                    ),
                    InkWell(
                      onTap: cartItem.product.soldByWeight
                          ? () async {
                              final w = await _promptWeight(cartItem.product);
                              if (w != null) {
                                await context
                                    .read<SalesProvider>()
                                    .updateCartItemQuantity(cartItem.id, w);
                              }
                            }
                          : null,
                      child: Container(
                        alignment: Alignment.center,
                        constraints: const BoxConstraints(minWidth: 26),
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: Text(
                          MoneyCalculator.formatQty(
                            cartItem.quantity,
                            byWeight: cartItem.product.soldByWeight == true,
                          ),
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: responsive.bodySmall,
                            color: colors.textPrimary,
                          ),
                        ),
                      ),
                    ),
                    _compactCartQtyButton(
                      context,
                      Icons.add_rounded,
                      () {
                        final step =
                            cartItem.product.soldByWeight ? 0.25 : 1.0;
                        context.read<SalesProvider>().updateCartItemQuantity(
                              cartItem.id,
                              cartItem.quantity + step,
                            );
                      },
                    ),
                    const SizedBox(width: 4),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => context
                          .read<SalesProvider>()
                          .removeFromCart(cartItem.id),
                      child: Container(
                        width: 24,
                        height: 24,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: colors.dangerSoft,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Icon(
                          Icons.close_rounded,
                          color: colors.danger,
                          size: 14,
                        ),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Compact green pill +/- stepper used inside cart item cards.
  Widget _compactCartQtyButton(
    BuildContext context,
    IconData icon,
    VoidCallback onPressed,
  ) {
    final colors = context.appColors;
    return Material(
      color: colors.primarySoft,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onPressed,
        child: SizedBox(
          width: 24,
          height: 24,
          child: Icon(icon, size: 14, color: colors.onPrimarySoft),
        ),
      ),
    );
  }

  /// Cart-line quantity with its selling unit:
  /// "0.500 kg" (weight), "3 pcs" (loose pieces), "2 boxes" (whole boxes),
  /// or a plain number for ordinary products.
  String _cartLineQtyLabel(dynamic item) {
    if (item.product.soldByWeight == true) {
      return '${MoneyCalculator.formatQty(item.quantity, byWeight: true)} kg';
    }
    if (item.loose == true) {
      final n = MoneyCalculator.formatQty(item.quantity);
      return '$n pc${item.quantity == 1 ? '' : 's'}';
    }
    if (item.isBox == true) {
      final n = MoneyCalculator.formatQty(item.quantity);
      return '$n box${item.quantity == 1 ? '' : 'es'}';
    }
    return MoneyCalculator.formatQty(item.quantity);
  }

  Widget _buildPaymentSection() {
    final colors = context.appColors;
    final responsive = context.responsive;
    return Container(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(top: BorderSide(color: colors.border)),
        boxShadow: [
          BoxShadow(
            color: colors.shadow,
            offset: const Offset(0, -4),
            blurRadius: 12,
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
            child: Consumer<SettingsProvider>(
              builder: (context, settingsProvider, _) {
                final currency = settingsProvider.settings.currencySymbol;
                return Consumer<SalesProvider>(
                  builder: (context, salesProvider, _) => Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // ── Customer + Discount on one crisp compact row ──
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: Consumer<CustomerProvider>(
                              builder: (context, custProv, _) {
                                return DropdownButtonFormField<String>(
                                  initialValue: _selectedCustomerId,
                                  isDense: true,
                                  isExpanded: true,
                                  decoration: const InputDecoration(
                                    labelText: 'Customer',
                                    prefixIcon: Icon(
                                      Icons.person_outline_rounded,
                                      size: 18,
                                    ),
                                    contentPadding: EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 8,
                                    ),
                                  ),
                                  items: [
                                    for (final c in custProv.customers)
                                      DropdownMenuItem(
                                        value: c.id,
                                        child: Text(
                                          c.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                  ],
                                  onChanged: (id) {
                                    setState(() {
                                      _selectedCustomerId = id;
                                    });
                                  },
                                );
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 2,
                            child: OutlinedButton.icon(
                              onPressed: salesProvider.cartItems.isEmpty
                                  ? null
                                  : _showDiscountDialog,
                              icon: const Icon(Icons.percent_rounded, size: 16),
                              label: Text(
                                salesProvider.totalDiscount > 0
                                    ? '-$currency ${salesProvider.totalDiscount.toStringAsFixed(0)}'
                                    : 'Discount',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: colors.onPrimarySoft,
                                backgroundColor:
                                    salesProvider.totalDiscount > 0
                                        ? colors.primarySoft
                                        : colors.surfaceMuted,
                                side: BorderSide(
                                  color: salesProvider.totalDiscount > 0
                                      ? colors.primary
                                      : colors.border,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 11,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                          if (salesProvider.totalDiscount > 0)
                            IconButton(
                              tooltip: 'Remove discount',
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(
                                width: 32,
                                height: 32,
                              ),
                              padding: EdgeInsets.zero,
                              icon: const Icon(Icons.close_rounded, size: 17),
                              color: colors.danger,
                              onPressed: () => context
                                  .read<SalesProvider>()
                                  .setGlobalDiscount(0),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      // ── Payment Method (always clearly visible) ──
                      Consumer<PaymentProvider>(
                        builder: (context, paymentProvider, _) => Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            PaymentMethodSelector(
                              selectedMethod:
                                  paymentProvider.selectedPaymentMethod,
                              onMethodSelected: (method) {
                                paymentProvider.setPaymentMethod(method);
                                setState(() {});
                              },
                              enabledMethods:
                                  paymentProvider.enabledPaymentMethods,
                            ),
                            if (paymentProvider.selectedPaymentMethod !=
                                PaymentMethod.cash)
                              PaymentMethodDetailsForm(
                                paymentMethod:
                                    paymentProvider.selectedPaymentMethod,
                                onDetailsChanged: (details) {
                                  paymentProvider.setPaymentDetails(details);
                                },
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          _buildPaymentFooter(responsive),
        ],
      ),
    );
  }

  /// Pinned footer: total, amount entry, change and Pay / Hold / Clear are
  /// always visible — nothing in the payment bar ever requires scrolling.
  Widget _buildPaymentFooter(ResponsiveSize responsive) {
    final colors = context.appColors;
    return Consumer3<SalesProvider, PaymentProvider, SettingsProvider>(
      builder: (context, salesProvider, paymentProvider, settingsProvider, _) {
        final method = paymentProvider.selectedPaymentMethod;
        final isSplit = method == PaymentMethod.split;
        final cashEntry = double.tryParse(_paymentController.text) ?? 0;
        final cardEntry =
            isSplit ? (double.tryParse(_cardAmountController.text) ?? 0) : 0;
        final received = cashEntry + cardEntry;
        final total = salesProvider.total;
        final change = MoneyCalculator.calculateChange(received, total);
        final hasPayment = _paymentController.text.isNotEmpty ||
            isSplit && _cardAmountController.text.isNotEmpty;
        final isValidPayment =
            MoneyCalculator.isPaymentSufficient(received, total);
        final currency = settingsProvider.settings.currencySymbol;

        return Container(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
          decoration: BoxDecoration(
            color: colors.surface,
            border: Border(top: BorderSide(color: colors.border)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Sub Total',
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.textSecondary,
                      ),
                    ),
                  ),
                  Text(
                    '$currency ${salesProvider.subtotal.toStringAsFixed(2)}',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: colors.textSecondary,
                    ),
                  ),
                ],
              ),
              if (salesProvider.totalDiscount > 0) ...[
                const SizedBox(height: 3),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Discount',
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.textSecondary,
                        ),
                      ),
                    ),
                    Text(
                      '-$currency ${salesProvider.totalDiscount.toStringAsFixed(2)}',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: colors.danger,
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Total Amount',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                  Text(
                    '$currency ${total.toStringAsFixed(2)}',
                    style: TextStyle(
                      fontSize: 21,
                      fontWeight: FontWeight.w900,
                      color: colors.textPrimary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // ── Amount entry (always visible) ─────────────────
              if (method == PaymentMethod.card)
                _buildCardExactBox(currency, total)
              else
                _buildAmountFields(currency, isSplit, responsive),
              if (isSplit && cashEntry > 0 && cashEntry < total)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    'Card must cover at least $currency '
                    '${(total - cashEntry).clamp(0.0, total).toStringAsFixed(2)}',
                    style: TextStyle(
                      fontSize: 11,
                      color: colors.textSecondary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              if (hasPayment)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Row(
                    children: [
                      Text(
                        'Paid $currency ${received.toStringAsFixed(2)}',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: colors.textSecondary,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        'Change: $currency ${change.toStringAsFixed(2)}',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                          color:
                              isValidPayment ? colors.success : colors.danger,
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              SizedBox(
                height: 44,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.primary,
                    foregroundColor: colors.onPrimary,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: salesProvider.cartItems.isEmpty
                      ? null
                      : () => unawaited(_confirmSale()),
                  icon: const Icon(Icons.check_circle_outline_rounded, size: 20),
                  label: Text(
                    'Complete Sale  ·  $currency ${total.toStringAsFixed(2)}',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        backgroundColor: colors.surfaceMuted,
                        foregroundColor: colors.textPrimary,
                        side: BorderSide(color: colors.border),
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        shape: const StadiumBorder(),
                      ),
                      onPressed: salesProvider.cartItems.isEmpty
                          ? null
                          : () {
                              salesProvider.holdBill();
                              _showSnackBar('Bill held successfully',
                                  isSuccess: true);
                              _clearForm();
                            },
                      icon: const Icon(Icons.pause_rounded, size: 17),
                      label: Text(
                        'Hold Bill',
                        style: TextStyle(
                          fontSize: responsive.bodySmall,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        backgroundColor: colors.surfaceMuted,
                        foregroundColor: colors.danger,
                        side: BorderSide(color: colors.border),
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        shape: const StadiumBorder(),
                      ),
                      onPressed: salesProvider.cartItems.isEmpty
                          ? null
                          : () {
                              salesProvider.clearCart();
                              _clearForm();
                            },
                      icon: const Icon(Icons.delete_outline_rounded, size: 17),
                      label: Text(
                        'Clear',
                        style: TextStyle(
                          fontSize: responsive.bodySmall,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  /// Prominent, filled input for the cash portion of the payment. Styled to be
  /// impossible to miss, with the currency prefix built in.
  Widget _buildAmountField({
    required TextEditingController controller,
    required String label,
    required String currency,
    FocusNode? focusNode,
    ValueChanged<String>? onSubmitted,
  }) {
    final colors = context.appColors;
    return Container(
      decoration: BoxDecoration(
        color: colors.primarySoft,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.primary, width: 1.6),
      ),
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        keyboardType: TextInputType.number,
        textInputAction: TextInputAction.done,
        onSubmitted: onSubmitted,
        style: TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w800,
          color: colors.textPrimary,
        ),
        decoration: InputDecoration(
          labelText: label,
          labelStyle: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
          prefixText: '$currency ',
          prefixStyle: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: colors.primary,
          ),
          border: InputBorder.none,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 14,
            vertical: 14,
          ),
          focusedBorder: InputBorder.none,
          enabledBorder: InputBorder.none,
        ),
      ),
    );
  }

  Widget _buildAmountFields(
    String currency,
    bool isSplit,
    ResponsiveSize responsive,
  ) {
    return Row(
      children: [
        Expanded(
          child: _buildAmountField(
            controller: _paymentController,
            focusNode: _paymentFocus,
            label: isSplit ? 'Cash Amount' : 'Amount Received',
            currency: currency,
            // Enter opens the bill. In split mode it first hops to the card
            // box, so both halves can be entered without leaving the keyboard.
            onSubmitted: (_) {
              if (isSplit) {
                _cardAmountFocus.requestFocus();
              } else {
                unawaited(_confirmSale());
              }
            },
          ),
        ),
        if (isSplit) ...[
          const SizedBox(width: 8),
          Expanded(
            child: _buildAmountField(
              controller: _cardAmountController,
              focusNode: _cardAmountFocus,
              label: 'Card Amount',
              currency: currency,
              onSubmitted: (_) => unawaited(_confirmSale()),
            ),
          ),
        ],
      ],
    );
  }

  /// Card payments always charge the exact total, shown prominently.
  Widget _buildCardExactBox(String currency, double total) {
    final colors = context.appColors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      decoration: BoxDecoration(
        color: colors.accent.withOpacity(0.09),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: colors.accent.withOpacity(0.5),
          width: 1.5,
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Icon(
                Icons.credit_card,
                color: colors.accent,
                size: 22,
              ),
              SizedBox(width: 8),
              Text(
                'Card — charge the exact total',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 14,
                ),
              ),
            ],
          ),
          Text(
            '$currency ${total.toStringAsFixed(2)}',
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w900,
              color: colors.accent,
            ),
          ),
        ],
      ),
    );
  }
}

/// Compact toast that floats at the top-right of the POS screen (above the
/// cart column). Inserted as an [OverlayEntry] by `_showSnackBar`.
class _PosToast extends StatefulWidget {
  const _PosToast({required this.message, required this.isSuccess});

  final String message;
  final bool isSuccess;

  @override
  State<_PosToast> createState() => _PosToastState();
}

class _PosToastState extends State<_PosToast>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 250),
  )..forward();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final color = widget.isSuccess ? colors.success : colors.danger;
    return Positioned(
      top: 72,
      right: 16,
      child: FadeTransition(
        opacity: _controller,
        child: SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(0.15, -0.1),
            end: Offset.zero,
          ).animate(CurvedAnimation(
            parent: _controller,
            curve: Curves.easeOutCubic,
          )),
          child: Material(
            color: Colors.transparent,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 320),
              padding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 10,
              ),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(10),
                boxShadow: [
                  BoxShadow(
                    color: color.withOpacity(0.35),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    widget.isSuccess
                        ? Icons.check_circle_outline
                        : Icons.error_outline,
                    color: Colors.white,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      widget.message,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Puts a thick, glowing ring around a dialog button whenever the keyboard
/// focus is on it (or inside it).
///
/// The cashier works the till from the keyboard, and driving the two buttons on
/// the bill prompt with ← / → was doing the right thing under the hood — the
/// focus simply moved to a button that painted no visible focus state, so it
/// looked like the arrow keys had done nothing. This makes the current button
/// unmistakable: a green ring plus a soft glow, animated so the eye catches it.
///
/// It only *watches* focus ([Focus.canRequestFocus] is false), so it adds no
/// stop of its own to the Tab/arrow order and the buttons keep working exactly
/// as before.
class _FocusRing extends StatefulWidget {
  const _FocusRing({required this.child});

  final Widget child;

  @override
  State<_FocusRing> createState() => _FocusRingState();
}

class _FocusRingState extends State<_FocusRing> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused != _focused && mounted) {
          setState(() => _focused = focused);
        }
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: _focused ? colors.primary : Colors.transparent,
            width: 2.5,
          ),
          boxShadow: _focused
              ? [
                  BoxShadow(
                    color: colors.primary.withOpacity(0.45),
                    blurRadius: 12,
                    spreadRadius: 1,
                  ),
                ]
              : const [],
        ),
        child: widget.child,
      ),
    );
  }
}

/// One of the two "how should this bill finish" choices on the sale-complete
/// dialog.
///
/// It paints itself green while it holds focus and plain white while it does
/// not, so the cashier can always see which choice is selected as they step
/// between the two with the arrow keys (or Tab). The focused one still
/// activates on Enter, exactly like a normal button.
class _SaleChoiceButton extends StatefulWidget {
  const _SaleChoiceButton({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.autofocus = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback onPressed;
  final bool autofocus;

  @override
  State<_SaleChoiceButton> createState() => _SaleChoiceButtonState();
}

class _SaleChoiceButtonState extends State<_SaleChoiceButton> {
  late final FocusNode _focusNode = FocusNode(debugLabel: widget.label);
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_onFocusChange);
  }

  void _onFocusChange() {
    if (mounted && _focusNode.hasFocus != _focused) {
      setState(() => _focused = _focusNode.hasFocus);
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final selected = _focused;
    return FilledButton.icon(
      focusNode: _focusNode,
      autofocus: widget.autofocus,
      style: FilledButton.styleFrom(
        backgroundColor: selected ? colors.primary : colors.surface,
        foregroundColor: selected ? Colors.white : colors.textPrimary,
        side: BorderSide(
          color: selected ? colors.primary : colors.textTertiary,
          width: 1.5,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        textStyle: const TextStyle(fontWeight: FontWeight.w700),
      ),
      onPressed: widget.onPressed,
      icon: Icon(widget.icon),
      label: Text(widget.label),
    );
  }
}
