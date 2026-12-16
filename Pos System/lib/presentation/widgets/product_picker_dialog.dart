import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/models/product.dart';
import '../providers/category_provider.dart';
import '../theme/app_colors.dart';

/// Search-and-pick dialog used wherever an item must be chosen from the whole
/// catalogue (GRN receive, supplier returns, ...).
///
/// Type to filter by name or barcode, narrow by category (so items kept in a
/// "No Barcode" category are one tap away) and optionally show only items with
/// no barcode. Pops the chosen [Product], or null if dismissed.
class ProductPickerDialog extends StatefulWidget {
  const ProductPickerDialog({
    required this.products,
    this.initial,
    this.title = 'Select Product',
    super.key,
  });

  final List<Product> products;
  final Product? initial;
  final String title;

  @override
  State<ProductPickerDialog> createState() => _ProductPickerDialogState();
}

class _ProductPickerDialogState extends State<ProductPickerDialog> {
  final TextEditingController _query = TextEditingController();
  String _categoryId = 'All';
  bool _noBarcodeOnly = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  List<Product> get _results {
    final q = _query.text.trim().toLowerCase();
    final list = widget.products.where((p) {
      if (_noBarcodeOnly && p.barcode.trim().isNotEmpty) return false;
      if (_categoryId != 'All' && p.categoryId != _categoryId) return false;
      if (q.isEmpty) return true;
      return p.name.toLowerCase().contains(q) ||
          p.barcode.toLowerCase().contains(q);
    }).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final categories = context.watch<CategoryProvider>().categories;
    final results = _results;
    final colors = context.appColors;
    return AlertDialog(
      title: Text(widget.title),
      contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      content: SizedBox(
        width: 520,
        height: 460,
        child: Column(
          children: [
            TextField(
              controller: _query,
              autofocus: true,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: 'Search by name or barcode...',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _query.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: () => setState(() => _query.clear()),
                      ),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              initialValue: _categoryId,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Category',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: [
                const DropdownMenuItem(
                  value: 'All',
                  child: Text('All Categories'),
                ),
                for (final c in categories)
                  DropdownMenuItem(value: c.id, child: Text(c.name)),
              ],
              onChanged: (v) => setState(() => _categoryId = v ?? 'All'),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: FilterChip(
                label: const Text('No barcode only'),
                selected: _noBarcodeOnly,
                onSelected: (v) => setState(() => _noBarcodeOnly = v),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '${results.length} item(s)',
                style: TextStyle(
                    fontSize: 12, color: colors.textSecondary),
              ),
            ),
            const Divider(height: 8),
            Expanded(
              child: results.isEmpty
                  ? const Center(child: Text('No products match your search'))
                  : ListView.builder(
                      itemCount: results.length,
                      itemBuilder: (context, i) {
                        final p = results[i];
                        return ListTile(
                          dense: true,
                          selected: p.id == widget.initial?.id,
                          leading: const Icon(Icons.inventory_2_outlined),
                          title: Text(p.name),
                          subtitle: Text(
                            '${p.barcode.trim().isEmpty ? 'No barcode' : p.barcode}'
                            '  ·  Stock: ${p.stockLabel(p.quantity)}',
                          ),
                          trailing: Text(p.sellingPrice.toStringAsFixed(2)),
                          onTap: () => Navigator.pop(context, p),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
