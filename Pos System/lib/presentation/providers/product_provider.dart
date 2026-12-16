import 'package:flutter/material.dart';
import '../../data/database/database_service.dart';
import '../../data/models/product.dart';
import '../../data/services/supabase_sync_service.dart';

class ProductProvider extends ChangeNotifier {
  final DatabaseService _dbService = DatabaseService();
  List<Product> _products = [];
  List<Product> _filteredProducts = [];
  String _searchQuery = '';
  String _selectedCategory = 'All';
  final List<String> _categories = ['All'];
  bool _isLoading = false;
  String _sortBy = 'name'; // 'name', 'category', 'barcode', 'price', 'stock'

  /// productId -> (soonest *future* expiry, newest expiry) across that
  /// product's stocked batches. Rebuilt with every [loadProducts] so the POS
  /// grid reflects real batch expiry (the product-level `expiryDate` column
  /// is never set by Inventory).
  Map<String, (DateTime?, DateTime?)> _expirySignals = {};

  bool get hasActiveFilters =>
      _searchQuery.trim().isNotEmpty || _selectedCategory != 'All';
  List<Product> get products =>
      hasActiveFilters ? _filteredProducts : _products;
  List<Product> get allProducts => _products;
  List<String> get categories => _categories;
  String get selectedCategory => _selectedCategory;
  bool get isLoading => _isLoading;
  String get sortBy => _sortBy;

  /// Soonest *future* expiry for [productId], or null when the product has no
  /// batch carrying a future expiry date. Drives the POS "Exp: X days" badge.
  DateTime? soonestExpiryFor(String productId) =>
      _expirySignals[productId]?.$1;

  /// Newest expiry of any stocked lot for [productId]. When this is already
  /// in the past, every remaining lot is expired.
  DateTime? latestExpiryFor(String productId) =>
      _expirySignals[productId]?.$2;

  Future<void> loadProducts() async {
    final wasLoading = _isLoading;
    _isLoading = true;
    // Only repaint at the *start* of a load. Reloads triggered by the LAN sync
    // arrive back-to-back, and notifying again here rebuilt the whole POS grid
    // twice for a single result.
    if (!wasLoading) notifyListeners();
    try {
      _products = await _dbService.getAllProducts();
      _updateCategories();
      _applyFiltersAndSort(notify: false);
      try {
        _expirySignals = await _dbService.getBatchExpirySignals();
      } catch (e) {
        debugPrint('Error loading batch expiry: $e');
        _expirySignals = {};
      }
    } catch (e) {
      debugPrint('Error loading products: $e');
      _products = [];
      _filteredProducts = [];
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> addProduct(Product product) async {
    try {
      // Ensure database is initialized
      await _dbService.database;

      // Insert the product
      await _dbService.insertProduct(product);

      SupabaseSyncService.instance.notifyDataChanged();

      // Reload all products
      await loadProducts();
    } catch (e) {
      debugPrint('Error adding product: $e');
      rethrow;
    }
  }

  Future<void> updateProduct(Product product) async {
    try {
      // Ensure database is initialized
      await _dbService.database;

      // Update the product
      await _dbService.updateProduct(product);

      SupabaseSyncService.instance.notifyDataChanged();

      // Reload all products
      await loadProducts();
    } catch (e) {
      debugPrint('Error updating product: $e');
      rethrow;
    }
  }

  Future<void> deleteProduct(String id) async {
    try {
      await _dbService.deleteProduct(id);
      await loadProducts();
      SupabaseSyncService.instance.notifyDataChanged();
    } catch (e) {
      debugPrint('Error deleting product: $e');
      rethrow;
    }
  }

  /// Applies a manual quantity change made in the Inventory form. The
  /// difference is moved through the product's stock batches and written to
  /// stock history, so the Batches/Expiry screens stay in step with the total.
  Future<void> adjustStock(
    String productId,
    double newQuantity, {
    String reason = 'Stock adjustment (Inventory edit)',
  }) async {
    try {
      await _dbService.database;
      await _dbService.adjustProductStock(
        productId: productId,
        newQuantity: newQuantity,
        reason: reason,
      );
      SupabaseSyncService.instance.notifyDataChanged();
      await loadProducts();
    } catch (e) {
      debugPrint('Error adjusting stock: $e');
      rethrow;
    }
  }

  Future<Product?> getProductByBarcode(String barcode) async =>
      _dbService.getProductByBarcode(barcode);

  /// Leading-zero-tolerant barcode lookup used by scale labels, where the item
  /// code on the label and the product barcode may differ only in leading zeros.
  Future<Product?> getProductByBarcodeLoose(String code) async =>
      _dbService.getProductByBarcodeLoose(code);

  /// Looks a product up by barcode, and falls back to its exact name / item
  /// code. Used by the POS scanner so any code the scanner sends works.
  Future<Product?> getProductByCode(String code) async =>
      _dbService.getProductByCode(code);

  void searchProducts(String query) {
    _searchQuery = query.trim();
    _applyFiltersAndSort();
  }

  void filterByCategory(String categoryId) {
    _selectedCategory = categoryId.isEmpty ? 'All' : categoryId;
    _applyFiltersAndSort();
  }

  void clearFilter() {
    _searchQuery = '';
    _selectedCategory = 'All';
    _applyFiltersAndSort();
  }

  /// Clears only the text search, keeping the selected category filter. The
  /// search box's clear (X) button uses this so it does not silently drop the
  /// category the user chose.
  void clearSearch() {
    _searchQuery = '';
    _applyFiltersAndSort();
  }

  void _updateCategories() {
    // Categories are now managed by CategoryProvider
    // Keep 'All' as the first option
    _categories.clear();
    _categories.add('All');
  }

  int getLowStockCount() =>
      _products.where((p) => p.quantity > 0 && p.quantity < 10).length;

  int getOutOfStockCount() => _products.where((p) => p.quantity <= 0).length;

  List<Product> getLowStockProducts() =>
      _products.where((p) => p.quantity > 0 && p.quantity < 10).toList();

  List<Product> getOutOfStockProducts() =>
      _products.where((p) => p.quantity <= 0).toList();

  /// The ONE stock-health view used by the redesigned dashboard, sidebar badge
  /// and alerts panel (Q1 decision).
  ///
  /// Rule: `qty <= 0` is **Out of stock**, `qty < (reorderLevel ?? 10)` is
  /// **Low**, everything above that is **Normal**. Reorder candidates are Low
  /// + Out. Read-only — the four dashboards' existing low/out methods above
  /// are left untouched.
  List<Product> get reorderCandidates =>
      List.unmodifiable(_products.where(_isReorderCandidate));

  bool _isReorderCandidate(Product p) {
    if (p.quantity <= 0) return true;
    return p.quantity < (p.reorderLevel ?? 10);
  }

  bool isProductAvailable(String productId) {
    final product = _products.firstWhere((p) => p.id == productId,
        orElse: () => Product(
              name: '',
              barcode: '',
              categoryId: '',
              buyingPrice: 0,
              sellingPrice: 0,
              quantity: 0,
            ));
    return product.quantity > 0;
  }

  void sortByName() {
    _sortBy = 'name';
    _applyFiltersAndSort();
  }

  void sortByCategory() {
    _sortBy = 'category';
    _applyFiltersAndSort();
  }

  void sortByBarcode() {
    _sortBy = 'barcode';
    _applyFiltersAndSort();
  }

  void sortByPrice() {
    _sortBy = 'price';
    _applyFiltersAndSort();
  }

  void sortByStock() {
    _sortBy = 'stock';
    _applyFiltersAndSort();
  }

  int _compareProducts(Product a, Product b) {
    switch (_sortBy) {
      case 'barcode':
        return a.barcode.compareTo(b.barcode);
      case 'category':
        final categoryCompare = a.categoryId.compareTo(b.categoryId);
        if (categoryCompare != 0) {
          return categoryCompare;
        }
        return a.name.compareTo(b.name);
      case 'price':
        return a.sellingPrice.compareTo(b.sellingPrice);
      case 'stock':
        return a.quantity.compareTo(b.quantity);
      case 'name':
      default:
        return a.name.compareTo(b.name);
    }
  }

  void _applyFiltersAndSort({bool notify = true}) {
    _products.sort(_compareProducts);

    if (!hasActiveFilters) {
      _filteredProducts = [];
      if (notify) {
        notifyListeners();
      }
      return;
    }

    final search = _searchQuery.toLowerCase();
    _filteredProducts = _products.where((product) {
      final matchesCategory =
          _selectedCategory == 'All' || product.categoryId == _selectedCategory;
      final matchesSearch = search.isEmpty ||
          product.name.toLowerCase().contains(search) ||
          product.barcode.toLowerCase().contains(search);
      return matchesCategory && matchesSearch;
    }).toList()
      ..sort(_compareProducts);

    if (notify) {
      notifyListeners();
    }
  }
}
