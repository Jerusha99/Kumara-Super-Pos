import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../../core/utils/money_calculator.dart';
import '../../../data/models/expense.dart';
import '../../providers/auth_provider.dart';
import '../../providers/expense_provider.dart';
import '../../theme/app_colors.dart';
import '../../widgets/custom_widgets.dart';

/// The orders the expense list can be read in. Date is first because that is
/// the normal way to read the book; the rest answer questions like "what did
/// salaries cost us" or "what were the biggest payouts" without an export.
enum _ExpenseSort {
  dateNewest('Date (newest first)'),
  dateOldest('Date (oldest first)'),
  nameAZ('Name (A–Z)'),
  nameZA('Name (Z–A)'),
  categoryAZ('Category (A–Z)'),
  amountHigh('Amount (highest first)'),
  amountLow('Amount (lowest first)');

  const _ExpenseSort(this.label);

  /// Shown in the dropdown.
  final String label;
}

class ExpenseManagementScreen extends StatefulWidget {
  const ExpenseManagementScreen({super.key});

  /// Reads the Amount field the way a cashier actually types it in the shop:
  /// "1,500", "Rs. 1,500", " 1500 " and "1500.00" all mean the same payout.
  ///
  /// Delegates to [MoneyCalculator.parseAmount], which every money field in
  /// the app shares (reload buy/sell/edit included) so one typing habit works
  /// everywhere.
  static double? parseAmount(String raw) => MoneyCalculator.parseAmount(raw);

  @override
  State<ExpenseManagementScreen> createState() =>
      _ExpenseManagementScreenState();
}

class _ExpenseManagementScreenState extends State<ExpenseManagementScreen> {
  static const _categories = [
    'Rent',
    'Salaries',
    'Utilities',
    'Supplies',
    'Transport',
    'Marketing',
    'Maintenance',
    'Other',
  ];

  /// How the list is ordered. Date is the default because the owner normally
  /// reads expenses day by day; the other modes answer the "how much did we
  /// spend on X" question without exporting anything.
  _ExpenseSort _sort = _ExpenseSort.dateNewest;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<ExpenseProvider>().loadExpenses();
    });
  }

  /// Orders the rows for the chosen [sort]. Sorted here, in the screen, so the
  /// provider keeps handing out the raw newest-first list every other view
  /// (the dashboard strip, the daily report) already relies on.
  List<Expense> _sorted(List<Expense> expenses) {
    final list = List<Expense>.from(expenses);
    int byDate(Expense a, Expense b) {
      // Same-day rows keep a stable order by the moment they were entered, so
      // a batch typed at closing still reads in the order it was keyed.
      final d = a.expenseDate.compareTo(b.expenseDate);
      return d != 0 ? d : a.createdAt.compareTo(b.createdAt);
    }

    switch (_sort) {
      case _ExpenseSort.dateNewest:
        list.sort((a, b) => byDate(b, a));
      case _ExpenseSort.dateOldest:
        list.sort(byDate);
      case _ExpenseSort.nameAZ:
        list.sort((a, b) => a.description
            .toLowerCase()
            .compareTo(b.description.toLowerCase()));
      case _ExpenseSort.nameZA:
        list.sort((a, b) => b.description
            .toLowerCase()
            .compareTo(a.description.toLowerCase()));
      case _ExpenseSort.categoryAZ:
        list.sort((a, b) {
          final c = a.category.toLowerCase().compareTo(
                b.category.toLowerCase(),
              );
          return c != 0 ? c : byDate(b, a);
        });
      case _ExpenseSort.amountHigh:
        list.sort((a, b) => b.amount.compareTo(a.amount));
      case _ExpenseSort.amountLow:
        list.sort((a, b) => a.amount.compareTo(b.amount));
    }
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const DashboardHeroPanel(
              title: 'Expense Tracking',
              subtitle: 'Record and manage business expenses',
              icon: Icons.receipt_long,
              colors: [Color(0xFFD4145A), Color(0xFFFBB03B)],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                ElevatedButton.icon(
                  onPressed: () => _showAddExpenseDialog(context),
                  icon: const Icon(Icons.add),
                  label: const Text('Add Expense'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: colors.primary,
                  ),
                ),
                const Spacer(),
                _buildSortControl(),
              ],
            ),
            const SizedBox(height: 12),
            Consumer<ExpenseProvider>(
              builder: (context, provider, _) =>
                  _buildTodayStrip(provider.expenses),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: Consumer<ExpenseProvider>(
                builder: (context, provider, _) {
                  if (provider.isLoading) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final expenses = _sorted(provider.expenses);
                  if (expenses.isEmpty) {
                    return const EmptyState(
                      icon: Icons.receipt_long,
                      title: 'No Expenses',
                      message: 'Tap "Add Expense" to record one',
                    );
                  }
                  return ListView.separated(
                    itemCount: expenses.length,
                    separatorBuilder: (_, __) => const Divider(height: 14),
                    itemBuilder: (context, index) {
                      final e = expenses[index];
                      return GroceryCard(
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Row(
                            children: [
                              Container(
                                width: 44,
                                height: 44,
                                decoration: BoxDecoration(
                                  color: colors.danger.withOpacity(0.15),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  Icons.money_off,
                                  color: colors.danger,
                                  size: 22,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      e.description,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 14,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    if (e.paidTo.isNotEmpty)
                                      Text(
                                        'Paid to ${e.paidTo}',
                                        style: TextStyle(
                                          color: colors.textPrimary,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    const SizedBox(height: 2),
                                    Text(
                                      '${e.category}  •  '
                                      '${DateFormat('MMM dd, yyyy').format(e.expenseDate)}  •  '
                                      '${DateFormat('hh:mm a').format(e.createdAt)}',
                                      style: TextStyle(
                                        color: colors.textSecondary,
                                        fontSize: 11,
                                      ),
                                    ),
                                    if (e.recordedBy.isNotEmpty)
                                      Text(
                                        'Recorded by ${e.recordedBy}',
                                        style: TextStyle(
                                          color: colors.textSecondary,
                                          fontSize: 11,
                                          fontStyle: FontStyle.italic,
                                        ),
                                      ),
                                    if (e.notes.isNotEmpty)
                                      Text(
                                        e.notes,
                                        style: TextStyle(
                                          color: colors.textSecondary,
                                          fontSize: 11,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              Text(
                                'Rs. ${e.amount.toStringAsFixed(2)}',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14,
                                  color: colors.danger,
                                ),
                              ),
                              const SizedBox(width: 8),
                              IconButton(
                                icon: Icon(Icons.delete_outline,
                                    size: 20, color: colors.danger),
                                tooltip: 'Delete',
                                onPressed: () => _confirmDelete(context, e),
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

  /// The "sort by" picker. A plain dropdown so it reads the same on the tills
  /// and on the owner's desk, and shows the whole choice list at a glance.
  Widget _buildSortControl() {
    final colors = context.appColors;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.sort, size: 18, color: colors.textSecondary),
        const SizedBox(width: 8),
        DropdownButtonHideUnderline(
          child: DropdownButton<_ExpenseSort>(
            value: _sort,
            borderRadius: BorderRadius.circular(10),
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: colors.textPrimary,
            ),
            items: [
              for (final option in _ExpenseSort.values)
                DropdownMenuItem<_ExpenseSort>(
                  value: option,
                  child: Text(option.label),
                ),
            ],
            onChanged: (value) {
              if (value == null) return;
              setState(() => _sort = value);
            },
          ),
        ),
      ],
    );
  }

  /// Cash paid out today — the figure the owner reconciles the drawer against
  /// at noon/end of day. Sums every expense dated today, whoever recorded it.
  Widget _buildTodayStrip(List<Expense> expenses) {
    final colors = context.appColors;
    final now = DateTime.now();
    final today = expenses.where((e) =>
        e.expenseDate.year == now.year &&
        e.expenseDate.month == now.month &&
        e.expenseDate.day == now.day);
    final total = today.fold<double>(0, (sum, e) => sum + e.amount);
    return GroceryCard(
      backgroundColor: colors.danger.withOpacity(0.08),
      child: Row(
        children: [
          Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              color: colors.danger.withOpacity(0.15),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(Icons.payments_outlined,
                color: colors.danger),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Cash paid out today',
                  style: TextStyle(
                    color: colors.textSecondary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  'Rs. ${total.toStringAsFixed(2)}',
                  style: TextStyle(
                    color: colors.danger,
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
          Text(
            '${today.length} payment${today.length == 1 ? '' : 's'}',
            style:
                TextStyle(color: colors.textSecondary, fontSize: 12),
          ),
        ],
      ),
    );
  }

  void _confirmDelete(BuildContext context, Expense expense) {
    final colors = context.appColors;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Expense'),
        content:
            Text('Delete "${expense.description}" for Rs. ${expense.amount.toStringAsFixed(2)}?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () async {
              // Awaited: an unawaited delete reported success while the row
              // survived, then "resurrected" on the next sync from the other
              // PC.
              try {
                await context
                    .read<ExpenseProvider>()
                    .deleteExpense(expense.id);
              } catch (e) {
                if (!ctx.mounted) return;
                showTopSnackBar(ctx, 
                  SnackBar(
                    content: Text('Could not delete expense: $e'),
                    backgroundColor: colors.danger,
                  ),
                );
                return;
              }
              if (ctx.mounted) Navigator.pop(ctx);
            },
            style:
                ElevatedButton.styleFrom(backgroundColor: colors.danger),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  void _showAddExpenseDialog(BuildContext context) {
    final colors = context.appColors;
    final descCtrl = TextEditingController();
    final paidToCtrl = TextEditingController();
    final amountCtrl = TextEditingController();
    final notesCtrl = TextEditingController();
    String selectedCategory = 'Other';
    DateTime selectedDate = DateTime.now();
    final recordedBy =
        context.read<AuthProvider>().currentUser?.fullName ?? '';

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Add Expense'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GroceryTextField(
                  controller: descCtrl,
                  label: 'Reason / what for',
                  hint: 'e.g. supplier delivery, cleaning, fuel',
                  prefixIcon: Icons.description,
                ),
                const SizedBox(height: 12),
                GroceryTextField(
                  controller: paidToCtrl,
                  label: 'Paid to (whom)',
                  hint: 'Supplier / worker / landlord name',
                  prefixIcon: Icons.person_outline,
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: selectedCategory,
                  decoration: const InputDecoration(
                    labelText: 'Category',
                    prefixIcon: Icon(Icons.category),
                  ),
                  items: _categories
                      .map((c) => DropdownMenuItem(value: c, child: Text(c)))
                      .toList(),
                  onChanged: (v) {
                    if (v != null) selectedCategory = v;
                  },
                ),
                const SizedBox(height: 12),
                GroceryTextField(
                  controller: amountCtrl,
                  label: 'Amount (Rs.)',
                  hint: 'Enter amount',
                  prefixIcon: Icons.monetization_on,
                  keyboardType: TextInputType.number,
                ),
                const SizedBox(height: 12),
                InkWell(
                  onTap: () async {
                    final picked = await showDatePicker(
                      context: ctx,
                      initialDate: selectedDate,
                      firstDate: DateTime(2020),
                      lastDate: DateTime.now(),
                    );
                    if (picked != null) {
                      selectedDate = picked;
                      setDialogState(() {});
                    }
                  },
                  child: InputDecorator(
                    decoration: const InputDecoration(
                      labelText: 'Date',
                      prefixIcon: Icon(Icons.calendar_today),
                    ),
                    child: Text(DateFormat('MMM dd, yyyy').format(selectedDate)),
                  ),
                ),
                const SizedBox(height: 12),
                GroceryTextField(
                  controller: notesCtrl,
                  label: 'Notes (optional)',
                  hint: 'Any additional details',
                  prefixIcon: Icons.notes,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () async {
                if (descCtrl.text.trim().isEmpty ||
                    paidToCtrl.text.trim().isEmpty ||
                    amountCtrl.text.trim().isEmpty) {
                  showTopSnackBar(context, 
                    SnackBar(
                      content: const Text('Please fill reason, paid-to and amount'),
                      backgroundColor: colors.danger,
                    ),
                  );
                  return;
                }
                final amount = ExpenseManagementScreen.parseAmount(
                  amountCtrl.text,
                );
                if (amount == null || amount <= 0) {
                  showTopSnackBar(context, 
                    SnackBar(
                      content: const Text('Please enter a valid amount'),
                      backgroundColor: colors.danger,
                    ),
                  );
                  return;
                }
                // Awaited on purpose: the insert used to be fire-and-forget,
                // so a failed save still popped the dialog and claimed
                // "Expense recorded" — the till paid a supplier, nothing was
                // written, and the cash-drawer figure never dropped.
                try {
                  await context.read<ExpenseProvider>().addExpense(
                        Expense(
                          description: descCtrl.text.trim(),
                          category: selectedCategory,
                          amount: amount,
                          paidTo: paidToCtrl.text.trim(),
                          expenseDate: selectedDate,
                          notes: notesCtrl.text.trim(),
                          recordedBy: recordedBy,
                        ),
                      );
                } catch (e) {
                  if (!mounted) return;
                  showTopSnackBar(context, 
                    SnackBar(
                      content: Text('Could not save expense: $e'),
                      backgroundColor: colors.danger,
                    ),
                  );
                  // Dialog stays open so the cashier sees the real problem
                  // and can retry instead of believing it was recorded.
                  return;
                }
                if (!mounted) return;
                if (ctx.mounted) Navigator.pop(ctx);
                showTopSnackBar(context, 
                  SnackBar(
                    content: const Text('Expense recorded'),
                    backgroundColor: colors.success,
                  ),
                );
              },
              style: ElevatedButton.styleFrom(
                  backgroundColor: colors.primary),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }
}
