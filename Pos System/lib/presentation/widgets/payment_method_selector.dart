import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../providers/payment_provider.dart';
import '../theme/app_colors.dart';

/// Row of payment-method buttons.
///
/// Touch selects a method by tapping it. For keyboard use the row keeps a focus
/// scope, so once focus is anywhere on it the ←/→ (or ↑/↓) arrow keys step
/// through the methods and Enter/Space picks the focused one — the cashier can
/// run the whole payment step without a mouse.
class PaymentMethodSelector extends StatefulWidget {
  final PaymentMethod? selectedMethod;
  final ValueChanged<PaymentMethod>? onMethodSelected;
  final List<PaymentMethod>? enabledMethods;
  final double? width;

  const PaymentMethodSelector({
    super.key,
    this.selectedMethod,
    this.onMethodSelected,
    this.enabledMethods,
    this.width,
  });

  @override
  State<PaymentMethodSelector> createState() => _PaymentMethodSelectorState();
}

class _PaymentMethodSelectorState extends State<PaymentMethodSelector> {
  final Map<PaymentMethod, FocusNode> _focusNodes = {};

  List<PaymentMethod> get _methods =>
      widget.enabledMethods ?? PaymentMethod.values;

  FocusNode _nodeFor(PaymentMethod method) => _focusNodes.putIfAbsent(
        method,
        () => FocusNode(debugLabel: 'payment-${method.name}'),
      );

  @override
  void dispose() {
    for (final node in _focusNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final methods = _methods;
    if (methods.length < 2) return KeyEventResult.ignored;

    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowRight || LogicalKeyboardKey.arrowDown => 1,
      LogicalKeyboardKey.arrowLeft || LogicalKeyboardKey.arrowUp => -1,
      _ => 0,
    };
    if (step == 0) return KeyEventResult.ignored;

    final current = methods.indexOf(widget.selectedMethod ?? methods.first);
    final next = ((current < 0 ? 0 : current) + step) % methods.length;
    final target = methods[next];
    widget.onMethodSelected?.call(target);
    // Move focus with the selection so a following Enter/Space confirms the
    // method the cashier just arrow-keyed onto.
    _nodeFor(target).requestFocus();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      // Not a tab stop itself; arrows are handled as they bubble up from the
      // method buttons, which stay individually focusable.
      canRequestFocus: false,
      onKeyEvent: _onKeyEvent,
      child: SizedBox(
        width: widget.width ?? double.infinity,
        child: Row(
          children: [
            for (var i = 0; i < _methods.length; i++) ...[
              if (i > 0) const SizedBox(width: 10),
              Expanded(
                child: PaymentMethodCard(
                  method: _methods[i],
                  focusNode: _nodeFor(_methods[i]),
                  isSelected: widget.selectedMethod == _methods[i],
                  onTap: () => widget.onMethodSelected?.call(_methods[i]),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class PaymentMethodDetailsForm extends StatefulWidget {
  final PaymentMethod paymentMethod;
  final ValueChanged<Map<String, dynamic>>? onDetailsChanged;

  const PaymentMethodDetailsForm({
    super.key,
    required this.paymentMethod,
    this.onDetailsChanged,
  });

  @override
  State<PaymentMethodDetailsForm> createState() =>
      _PaymentMethodDetailsFormState();
}

class _PaymentMethodDetailsFormState extends State<PaymentMethodDetailsForm> {
  late final TextEditingController _firstController;
  late final TextEditingController _secondController;

  @override
  void initState() {
    super.initState();
    _firstController = TextEditingController();
    _secondController = TextEditingController();
  }

  @override
  void dispose() {
    _firstController.dispose();
    _secondController.dispose();
    super.dispose();
  }

  void _emitDetails({required String firstKey, required String secondKey}) {
    widget.onDetailsChanged?.call({
      firstKey: _firstController.text,
      secondKey: _secondController.text,
      'timestamp': DateTime.now().toIso8601String(),
    });
  }

  @override
  Widget build(BuildContext context) {
    switch (widget.paymentMethod) {
      case PaymentMethod.card:
      case PaymentMethod.split:
        return _buildForm(
          firstLabel: 'Card Last 4 Digits (optional)',
          secondLabel: 'Transaction / Approval ID (optional)',
          firstKeyboardType: TextInputType.number,
          firstMaxLength: 4,
          firstKey: widget.paymentMethod == PaymentMethod.split
              ? 'splitCardLast4'
              : 'cardLast4',
          secondKey: widget.paymentMethod == PaymentMethod.split
              ? 'splitTransactionId'
              : 'transactionId',
        );
      case PaymentMethod.cash:
        return const SizedBox.shrink();
    }
  }

  Widget _buildForm({
    required String firstLabel,
    required String secondLabel,
    required String firstKey,
    required String secondKey,
    TextInputType firstKeyboardType = TextInputType.text,
    TextInputType secondKeyboardType = TextInputType.text,
    int? firstMaxLength,
    int? secondMaxLines,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: TextField(
              controller: _firstController,
              keyboardType: firstKeyboardType,
              maxLength: firstMaxLength,
              decoration: InputDecoration(
                labelText: firstLabel,
                isDense: true,
                counterText: '',
              ),
              onChanged: (_) =>
                  _emitDetails(firstKey: firstKey, secondKey: secondKey),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: TextField(
              controller: _secondController,
              keyboardType: secondKeyboardType,
              maxLines: secondMaxLines,
              decoration: InputDecoration(
                labelText: secondLabel,
                isDense: true,
              ),
              onChanged: (_) =>
                  _emitDetails(firstKey: firstKey, secondKey: secondKey),
            ),
          ),
        ],
      ),
    );
  }
}

class PaymentMethodCard extends StatelessWidget {
  final PaymentMethod method;
  final bool isSelected;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  const PaymentMethodCard({
    super.key,
    required this.method,
    required this.isSelected,
    required this.onTap,
    this.focusNode,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return InkWell(
      focusNode: focusNode,
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            width: double.infinity,
            height: 44,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: isSelected ? colors.primarySoft : colors.surfaceMuted,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: isSelected ? colors.primary : colors.border,
                width: isSelected ? 1.5 : 1,
              ),
            ),
            child: Icon(
              method.icon,
              color: isSelected ? colors.onPrimarySoft : colors.textPrimary,
              size: 20,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            method.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
              color: isSelected ? colors.onPrimarySoft : colors.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
