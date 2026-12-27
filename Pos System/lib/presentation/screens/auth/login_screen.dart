import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/auth_provider.dart';
import '../../providers/settings_provider.dart';

/// Split-screen curved forest-emerald Login UI matching the requested layout,
/// adapted for a supermarket POS with temporary Admin & Cashier demo quick-fill.
class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen>
    with SingleTickerProviderStateMixin {
  static const Color _bgDeep = Color(0xFF1E4033);
  static const Color _panelGreen = Color(0xFF285040);
  static const Color _fieldDark = Color(0xFF1B3A2E);
  static const Color _ctaTeal = Color(0xFF5FA8A3);
  static const Color _mintBlob = Color(0xFFD5E6DF);
  static const Color _brandEmerald = Color(0xFF0A9D3F);

  late final TextEditingController _usernameController;
  late final TextEditingController _passwordController;
  final FocusNode _usernameFocus = FocusNode();
  final FocusNode _passwordFocus = FocusNode();
  late final AnimationController _entranceController;
  late final Animation<double> _cardFade;
  late final Animation<double> _cardScale;

  bool _isLoading = false;
  String? _errorMessage;
  bool _showPassword = false;
  String? _selectedDemoRole;

  @override
  void initState() {
    super.initState();
    _usernameController = TextEditingController();
    _passwordController = TextEditingController();
    _entranceController = AnimationController(
      duration: const Duration(milliseconds: 650),
      vsync: this,
    )..forward();

    _cardFade = CurvedAnimation(
      parent: _entranceController,
      curve: Curves.easeOutCubic,
    );
    _cardScale = Tween<double>(begin: 0.96, end: 1.0).animate(
      CurvedAnimation(
        parent: _entranceController,
        curve: Curves.easeOutCubic,
      ),
    );
  }

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    _usernameFocus.dispose();
    _passwordFocus.dispose();
    _entranceController.dispose();
    super.dispose();
  }

  Future<void> _handleLogin() async {
    if (_isLoading) return;
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final authProvider = context.read<AuthProvider>();
    final success = await authProvider.login(
      _usernameController.text,
      _passwordController.text,
    );

    if (!mounted) return;
    if (success) {
      Navigator.of(context).pushReplacementNamed('/home');
    } else {
      setState(() {
        _isLoading = false;
        _errorMessage =
            authProvider.lastLoginTrouble ?? 'Invalid username or password';
      });
    }
  }

  void _fillDemoCredentials({
    required String role,
    required String username,
    required String password,
  }) {
    setState(() {
      _selectedDemoRole = role;
      _usernameController.text = username;
      _passwordController.text = password;
      _errorMessage = null;
    });
    _passwordFocus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final shopName = context.select<SettingsProvider, String>(
      (s) => s.settings.shopName.trim(),
    );
    final displayName = shopName.isEmpty ? 'SUPERMARKET POS' : shopName;

    return Scaffold(
      backgroundColor: _bgDeep,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Soft translucent green decorative backdrop circles
          const Positioned.fill(
            child: CustomPaint(painter: _BackdropCirclesPainter()),
          ),
          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(28),
              child: FadeTransition(
                opacity: _cardFade,
                child: ScaleTransition(
                  scale: _cardScale,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final wide = MediaQuery.of(context).size.width >= 820;
                      final cardWidth =
                          math.min(980.0, math.max(360.0, constraints.maxWidth));
                      return Container(
                        width: cardWidth,
                        constraints: const BoxConstraints(minHeight: 580),
                        decoration: BoxDecoration(
                          color: _panelGreen,
                          borderRadius: BorderRadius.circular(28),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.34),
                              blurRadius: 42,
                              offset: const Offset(0, 20),
                            ),
                          ],
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: wide
                            ? Stack(
                                children: [
                                  // White curved wave spanning the left side
                                  const Positioned.fill(
                                    child: CustomPaint(
                                      painter: _CurvedWhitePanelPainter(),
                                    ),
                                  ),
                                  SizedBox(
                                    height: 600,
                                    child: Row(
                                      children: [
                                        Expanded(
                                          flex: 46,
                                          child: _buildLeftBrandPanel(
                                            displayName,
                                          ),
                                        ),
                                        Expanded(
                                          flex: 54,
                                          child: _buildRightFormPanel(
                                            displayName,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              )
                            : _buildRightFormPanel(
                                displayName,
                                showCompactBrand: true,
                              ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLeftBrandPanel(String displayName) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(36, 30, 56, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Top-left logo + shop title
          Row(
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xFFE5F6EC),
                  border: Border.all(
                    color: _brandEmerald.withValues(alpha: 0.3),
                    width: 1.5,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: Image.asset(
                  'assets/images/new_shop_logo.png',
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const Icon(
                    Icons.storefront_rounded,
                    color: _brandEmerald,
                    size: 26,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      displayName.toUpperCase(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: _panelGreen,
                        fontSize: 15.5,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.6,
                        height: 1.15,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Supermarket POS System',
                      style: TextStyle(
                        color: _panelGreen.withValues(alpha: 0.65),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          // Center organic mint blob with custom supermarket illustration
          const Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: 1.08,
                child: CustomPaint(
                  painter: _SupermarketIllustrationPainter(
                    blobColor: _mintBlob,
                    darkGreen: _panelGreen,
                    emerald: _brandEmerald,
                    teal: _ctaTeal,
                  ),
                ),
              ),
            ),
          ),
          // Footer note
          Text(
            '© ${DateTime.now().year} $displayName\n'
            'Local Database · Cloud Backup Ready',
            style: TextStyle(
              color: _panelGreen.withValues(alpha: 0.58),
              fontSize: 10.5,
              height: 1.45,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRightFormPanel(
    String displayName, {
    bool showCompactBrand = false,
  }) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        showCompactBrand ? 32 : 52,
        36,
        showCompactBrand ? 32 : 44,
        24,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (showCompactBrand) ...[
            Row(
              children: [
                Container(
                  width: 42,
                  height: 42,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white12,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Image.asset(
                    'assets/images/new_shop_logo.png',
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const Icon(
                      Icons.storefront_rounded,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(
                    displayName,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),
          ] else
            const Spacer(flex: 2),

          const Text(
            'Login',
            style: TextStyle(
              color: Colors.white,
              fontSize: 34,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Sign in to continue to your POS workspace',
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.72),
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 24),

          // Error message banner
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            child: _errorMessage != null
                ? Container(
                    key: const ValueKey('err'),
                    margin: const EdgeInsets.only(bottom: 16),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 11,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFD93838).withValues(alpha: 0.22),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: const Color(0xFFFF8F8F).withValues(alpha: 0.55),
                      ),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.error_outline_rounded,
                          color: Color(0xFFFFD0D0),
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _errorMessage!,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(key: ValueKey('ok')),
          ),

          // Username
          const Text(
            'Username',
            style: TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          _buildDarkField(
            controller: _usernameController,
            focusNode: _usernameFocus,
            hint: 'Enter your username',
            prefixIcon: Icons.person_outline_rounded,
            autofocus: true,
            textInputAction: TextInputAction.next,
            onSubmitted: (_) => _passwordFocus.requestFocus(),
          ),
          const SizedBox(height: 16),

          // Password
          const Text(
            'Password',
            style: TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          _buildDarkField(
            controller: _passwordController,
            focusNode: _passwordFocus,
            hint: 'Enter your password',
            prefixIcon: Icons.lock_outline_rounded,
            obscureText: !_showPassword,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _handleLogin(),
            suffixIcon: IconButton(
              onPressed: () => setState(() => _showPassword = !_showPassword),
              icon: Icon(
                _showPassword
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                color: Colors.white.withValues(alpha: 0.6),
                size: 19,
              ),
            ),
          ),
          const SizedBox(height: 18),

          // Temporary Demo Login Menu (Admin & Cashier quick-fill)
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.12),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.science_outlined,
                      size: 14,
                      color: Colors.white.withValues(alpha: 0.72),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Demo Login (Temporary)',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.8),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _demoPill(
                        label: 'Admin',
                        icon: Icons.admin_panel_settings_outlined,
                        selected: _selectedDemoRole == 'admin',
                        onTap: () => _fillDemoCredentials(
                          role: 'admin',
                          username: 'admin',
                          password: '801021',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _demoPill(
                        label: 'Cashier',
                        icon: Icons.point_of_sale_rounded,
                        selected: _selectedDemoRole == 'cashier',
                        onTap: () => _fillDemoCredentials(
                          role: 'cashier',
                          username: 'cashier',
                          password: '1234',
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),

          // Primary pill Login button (matching reference soft teal-mint CTA)
          SizedBox(
            height: 48,
            child: ElevatedButton(
              onPressed: _isLoading ? null : _handleLogin,
              style: ElevatedButton.styleFrom(
                backgroundColor: _ctaTeal,
                foregroundColor: Colors.white,
                disabledBackgroundColor: _ctaTeal.withValues(alpha: 0.55),
                elevation: 0,
                shape: const StadiumBorder(),
              ),
              child: _isLoading
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                      ),
                    )
                  : const Text(
                      'Login to POS',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.2,
                      ),
                    ),
            ),
          ),
          if (!showCompactBrand) const Spacer(flex: 2),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerRight,
            child: Text(
              'Admin & Cashier access · Offline ready\n'
              'Contact your system provider for help',
              textAlign: TextAlign.right,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.52),
                fontSize: 10.5,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDarkField({
    required TextEditingController controller,
    required FocusNode focusNode,
    required String hint,
    required IconData prefixIcon,
    bool obscureText = false,
    bool autofocus = false,
    TextInputAction? textInputAction,
    ValueChanged<String>? onSubmitted,
    Widget? suffixIcon,
  }) {
    return TextFormField(
      controller: controller,
      focusNode: focusNode,
      obscureText: obscureText,
      autofocus: autofocus,
      textInputAction: textInputAction,
      onFieldSubmitted: onSubmitted,
      cursorColor: _ctaTeal,
      style: const TextStyle(
        color: Colors.white,
        fontSize: 14,
        fontWeight: FontWeight.w500,
      ),
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(
          color: Colors.white.withValues(alpha: 0.45),
          fontSize: 13.5,
        ),
        filled: true,
        fillColor: _fieldDark,
        prefixIcon: Icon(
          prefixIcon,
          color: Colors.white.withValues(alpha: 0.55),
          size: 19,
        ),
        suffixIcon: suffixIcon,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 18,
          vertical: 15,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: BorderSide(
            color: Colors.white.withValues(alpha: 0.06),
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(999),
          borderSide: const BorderSide(color: _ctaTeal, width: 1.6),
        ),
      ),
    );
  }

  Widget _demoPill({
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: _isLoading ? null : onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 10),
        decoration: BoxDecoration(
          color: selected
              ? _ctaTeal.withValues(alpha: 0.35)
              : Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected
                ? _ctaTeal
                : Colors.white.withValues(alpha: 0.16),
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 16, color: Colors.white),
            const SizedBox(width: 6),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Paints soft translucent decorative circles on the deep forest-green screen.
class _BackdropCirclesPainter extends CustomPainter {
  const _BackdropCirclesPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final p1 = Paint()..color = const Color(0xFF336652).withValues(alpha: 0.45);
    final p2 = Paint()..color = const Color(0xFF5FA8A3).withValues(alpha: 0.16);
    final p3 = Paint()..color = Colors.white.withValues(alpha: 0.06);

    canvas.drawCircle(Offset(size.width * 0.08, size.height * 0.92), 210, p1);
    canvas.drawCircle(Offset(size.width * 0.92, size.height * 0.1), 190, p1);
    canvas.drawCircle(Offset(size.width * 0.96, size.height * 0.88), 110, p2);
    canvas.drawCircle(Offset(size.width * 0.24, size.height * 0.08), 54, p2);
    canvas.drawCircle(Offset(size.width * 0.05, size.height * 0.16), 16, p3);
    canvas.drawCircle(Offset(size.width * 0.88, size.height * 0.72), 22, p3);
    canvas.drawCircle(Offset(size.width * 0.62, size.height * 0.06), 10, p3);
    canvas.drawCircle(Offset(size.width * 0.42, size.height * 0.94), 14, p3);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Paints the smooth organic wavy white left panel over the dark-green card.
class _CurvedWhitePanelPainter extends CustomPainter {
  const _CurvedWhitePanelPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(w * 0.41, 0)
      ..cubicTo(
        w * 0.44,
        h * 0.22,
        w * 0.47,
        h * 0.36,
        w * 0.45,
        h * 0.58,
      )
      ..cubicTo(
        w * 0.44,
        h * 0.76,
        w * 0.42,
        h * 0.89,
        w * 0.39,
        h,
      )
      ..lineTo(0, h)
      ..close();

    canvas.drawPath(path, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Clean vector supermarket illustration inside an organic mint blob — matching
/// the airy visual balance of the reference login art.
class _SupermarketIllustrationPainter extends CustomPainter {
  const _SupermarketIllustrationPainter({
    required this.blobColor,
    required this.darkGreen,
    required this.emerald,
    required this.teal,
  });

  final Color blobColor;
  final Color darkGreen;
  final Color emerald;
  final Color teal;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    // Outer organic mint blob
    final blob = Path()
      ..moveTo(w * 0.18, h * 0.26)
      ..cubicTo(w * 0.24, h * 0.08, w * 0.66, h * 0.08, w * 0.78, h * 0.26)
      ..cubicTo(w * 0.94, h * 0.48, w * 0.86, h * 0.82, w * 0.60, h * 0.86)
      ..cubicTo(w * 0.34, h * 0.92, w * 0.08, h * 0.78, w * 0.12, h * 0.52)
      ..cubicTo(w * 0.14, h * 0.40, w * 0.14, h * 0.34, w * 0.18, h * 0.26)
      ..close();
    canvas.drawPath(blob, Paint()..color = blobColor.withValues(alpha: 0.75));

    // Inner softer halo circle
    canvas.drawCircle(
      Offset(w * 0.50, h * 0.52),
      w * 0.26,
      Paint()..color = teal.withValues(alpha: 0.14),
    );

    // Floating bubbles around illustration
    final bubble = Paint()..color = blobColor.withValues(alpha: 0.6);
    canvas.drawCircle(Offset(w * 0.16, h * 0.20), w * 0.036, bubble);
    canvas.drawCircle(Offset(w * 0.84, h * 0.18), w * 0.030, bubble);
    canvas.drawCircle(Offset(w * 0.87, h * 0.62), w * 0.042, bubble);
    canvas.drawCircle(Offset(w * 0.22, h * 0.86), w * 0.025, bubble);

    // Ground shadow under basket/storefront
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(w * 0.50, h * 0.74),
        width: w * 0.54,
        height: h * 0.05,
      ),
      Paint()..color = darkGreen.withValues(alpha: 0.12),
    );

    // Storefront awning body
    final storeRect = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset(w * 0.50, h * 0.54),
        width: w * 0.44,
        height: h * 0.30,
      ),
      const Radius.circular(14),
    );
    canvas.drawRRect(storeRect, Paint()..color = Colors.white);
    canvas.drawRRect(
      storeRect,
      Paint()
        ..color = darkGreen.withValues(alpha: 0.18)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );

    // Storefront window & door
    final doorRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(w * 0.45, h * 0.55, w * 0.10, h * 0.14),
      const Radius.circular(6),
    );
    canvas.drawRRect(doorRect, Paint()..color = teal.withValues(alpha: 0.55));
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.31, h * 0.54, w * 0.11, h * 0.09),
        const Radius.circular(6),
      ),
      Paint()..color = blobColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.58, h * 0.54, w * 0.11, h * 0.09),
        const Radius.circular(6),
      ),
      Paint()..color = blobColor,
    );

    // Striped emerald & mint awning canopy
    const stripes = 6;
    final awningLeft = w * 0.25;
    final awningTop = h * 0.37;
    final stripeW = (w * 0.50) / stripes;
    for (var i = 0; i < stripes; i++) {
      final r = RRect.fromRectAndCorners(
        Rect.fromLTWH(awningLeft + i * stripeW, awningTop, stripeW + 1, h * 0.09),
        bottomLeft: const Radius.circular(8),
        bottomRight: const Radius.circular(8),
        topLeft: i == 0 ? const Radius.circular(8) : Radius.zero,
        topRight: i == stripes - 1 ? const Radius.circular(8) : Radius.zero,
      );
      canvas.drawRRect(
        r,
        Paint()..color = i.isEven ? darkGreen : const Color(0xFF39A96B),
      );
    }

    // Shopping bag floating playfully on the top right
    canvas.save();
    canvas.translate(w * 0.72, h * 0.30);
    canvas.rotate(0.18);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-20, -14, 40, 44),
        const Radius.circular(8),
      ),
      Paint()..color = darkGreen,
    );
    canvas.drawArc(
      const Rect.fromLTWH(-10, -24, 20, 18),
      math.pi,
      math.pi,
      false,
      Paint()
        ..color = darkGreen
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3,
    );
    canvas.drawCircle(
      const Offset(0, 8),
      7,
      Paint()..color = const Color(0xFFF5C942),
    );
    canvas.restore();

    // Small grocery basket & produce dots on left
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.19, h * 0.62, w * 0.15, h * 0.10),
        const Radius.circular(6),
      ),
      Paint()..color = emerald,
    );
    canvas.drawCircle(
      Offset(w * 0.23, h * 0.60),
      w * 0.025,
      Paint()..color = const Color(0xFFF06A5A),
    );
    canvas.drawCircle(
      Offset(w * 0.28, h * 0.59),
      w * 0.026,
      Paint()..color = const Color(0xFFF5C942),
    );
    canvas.drawCircle(
      Offset(w * 0.26, h * 0.57),
      w * 0.022,
      Paint()..color = const Color(0xFF43C471),
    );

    // Floating barcode/receipt card on top left
    canvas.save();
    canvas.translate(w * 0.27, h * 0.29);
    canvas.rotate(-0.14);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-20, -14, 40, 28),
        const Radius.circular(7),
      ),
      Paint()..color = Colors.white,
    );
    final linePaint = Paint()
      ..color = darkGreen.withValues(alpha: 0.55)
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(-12, -5), const Offset(10, -5), linePaint);
    canvas.drawLine(const Offset(-12, 2), const Offset(4, 2), linePaint);
    canvas.drawLine(const Offset(-12, 8), const Offset(12, 8), linePaint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
