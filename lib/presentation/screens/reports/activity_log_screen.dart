import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../../data/models/activity_log.dart';
import '../../components/app_states.dart';
import '../../providers/activity_log_provider.dart';
import '../../theme/app_colors.dart';
import '../../widgets/custom_widgets.dart';

/// The shop's activity log: who did what, when.
///
/// Every stock change, goods-received note, reload edit and bill action is
/// stamped with the signed-in user, so a cashier (or the owner) can always see
/// who moved stock and when. Read-only by design — the rows are written by the
/// modules that make the change, never typed in here.
class ActivityLogScreen extends StatefulWidget {
  const ActivityLogScreen({super.key});

  @override
  State<ActivityLogScreen> createState() => _ActivityLogScreenState();
}

class _ActivityLogScreenState extends State<ActivityLogScreen> {
  static const _categories = <String>[
    '',
    'Inventory',
    'GRN',
    'Reload',
    'Bills',
    'Refunds',
    'Expenses',
    'Suppliers',
  ];

  String _category = '';
  DateTime? _from;
  DateTime? _to;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    await context.read<ActivityLogProvider>().load(
          category: _category,
          from: _from,
          to: _to,
        );
  }

  Future<void> _pickRange() async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 3),
      lastDate: now,
      initialDateRange: _from != null && _to != null
          ? DateTimeRange(start: _from!, end: _to!)
          : DateTimeRange(
              start: now.subtract(const Duration(days: 6)),
              end: now,
            ),
      helpText: 'Filter activity by date',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _from = DateTime(picked.start.year, picked.start.month, picked.start.day);
      _to = DateTime(
          picked.end.year, picked.end.month, picked.end.day, 23, 59, 59);
    });
    await _load();
  }

  void _clearRange() {
    setState(() {
      _from = null;
      _to = null;
    });
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ActivityLogProvider>();
    final entries = provider.entries;

    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const DashboardHeroPanel(
              title: 'Activity Log',
              subtitle: 'Who changed what, and when — inventory, GRN, reload '
                  'and bills',
              icon: Icons.history,
              colors: [Color(0xFF4A00E0), Color(0xFF8E2DE2)],
            ),
            const SizedBox(height: 12),
            _buildFilters(context, entries.length),
            const SizedBox(height: 12),
            Expanded(
              child: provider.isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : entries.isEmpty
                      ? Center(
                          child: AppEmptyState(
                            icon: Icons.history_toggle_off,
                            title: 'No activity yet',
                            message: _from == null
                                ? 'Stock changes, GRN entries and reload edits '
                                    'will be listed here as they happen.'
                                : 'Nothing was changed in the chosen dates.',
                            compact: true,
                          ),
                        )
                      : _buildList(entries),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFilters(BuildContext context, int count) {
    final colors = context.appColors;
    final rangeLabel = (_from == null || _to == null)
        ? 'All dates'
        : '${DateFormat('dd MMM yyyy').format(_from!)} – '
            '${DateFormat('dd MMM yyyy').format(_to!)}';
    return GroceryCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '$count entr${count == 1 ? 'y' : 'ies'}',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: colors.textPrimary,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: _pickRange,
                icon: const Icon(Icons.date_range, size: 18),
                label: Text(rangeLabel),
              ),
              if (_from != null)
                IconButton(
                  tooltip: 'Clear dates',
                  onPressed: _clearRange,
                  icon: const Icon(Icons.close, size: 18),
                ),
              IconButton(
                tooltip: 'Refresh',
                onPressed: _load,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final c in _categories)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(c.isEmpty ? 'All' : c),
                      selected: _category == c,
                      onSelected: (_) {
                        setState(() => _category = c);
                        _load();
                      },
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildList(List<ActivityLogEntry> entries) {
    return ListView.separated(
      itemCount: entries.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (context, index) => _ActivityTile(entry: entries[index]),
    );
  }
}

class _ActivityTile extends StatelessWidget {
  const _ActivityTile({required this.entry});

  final ActivityLogEntry entry;

  static final _stamp = DateFormat('dd MMM yyyy, hh:mm a');

  IconData get _icon {
    switch (entry.category) {
      case 'Inventory':
        return Icons.inventory_2;
      case 'GRN':
        return Icons.assignment_turned_in;
      case 'Reload':
        return Icons.sim_card;
      case 'Bills':
        return Icons.receipt_long;
      case 'Refunds':
        return Icons.assignment_return;
      case 'Expenses':
        return Icons.receipt;
      case 'Suppliers':
        return Icons.business;
      default:
        return Icons.history;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return ListTile(
      dense: true,
      leading: CircleAvatar(
        radius: 18,
        backgroundColor: colors.primary.withOpacity(0.12),
        child: Icon(_icon, size: 18, color: colors.primary),
      ),
      title: Text(
        entry.detail.isEmpty ? entry.action : entry.detail,
        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${entry.category} · ${entry.action}'
              '${entry.entityName.isEmpty ? '' : ' · ${entry.entityName}'}',
              style: TextStyle(fontSize: 12, color: colors.textSecondary),
            ),
            if (entry.oldValue.isNotEmpty || entry.newValue.isNotEmpty)
              Text(
                '${entry.oldValue.isEmpty ? '—' : entry.oldValue} → '
                '${entry.newValue.isEmpty ? '—' : entry.newValue}',
                style: TextStyle(
                    fontSize: 11.5, color: colors.textSecondary),
              ),
          ],
        ),
      ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(
            entry.userName.isEmpty ? 'System' : entry.userName,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
          Text(
            _stamp.format(entry.createdAt),
            style: TextStyle(fontSize: 11, color: colors.textSecondary),
          ),
        ],
      ),
    );
  }
}
