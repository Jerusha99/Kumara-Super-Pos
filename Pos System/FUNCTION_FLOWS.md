# New Shop POS — Function / Working Flows (Key Files)

This document maps the main system functions to the Dart files that implement them in this copy.

> Note: this is a source/reference copy. It includes UI + core + data/service layers and `pubspec.yaml` so the working flow is visible. Secrets/config values that should not be public (e.g. real Supabase project keys) are redacted in `lib/data/config/cloud_config.dart`.

## 1) App startup & initialization
**Flow:** App starts (`main.dart`) -> initializes Windows/window manager and local DB -> recovers preferences/startup logs if needed -> loads providers/services (auth, settings/theme, backup, network, sync) -> opens login/home shell.
**Key files:**
- `lib/main.dart`
- `lib/core/utils/startup_log.dart`
- `lib/core/utils/preferences_recovery.dart`
- `lib/data/database/database_service.dart`
- `lib/presentation/providers/auth_provider.dart`
- `lib/presentation/providers/settings_provider.dart`
- `lib/presentation/providers/theme_provider.dart`

## 2) Login / authentication / role access
**Flow:** User enters credentials on login screen -> `AuthProvider`/`AuthService` validates against local users table -> role is resolved (admin/cashier) -> `HomeScreen` builds menu/shell based on role -> cashier restrictions applied (no Sales by Day / Activity Log, inventory read-only).
**Key files:**
- `lib/presentation/screens/auth/login_screen.dart`
- `lib/presentation/providers/auth_provider.dart`
- `lib/data/services/auth_service.dart`
- `lib/data/models/user.dart`
- `lib/data/database/database_service.dart` (users/auth tables/queries)
- `lib/presentation/screens/dashboard/home_screen.dart`
- `lib/presentation/shell/app_sidebar.dart`

## 3) POS billing / checkout flow
**Flow:** Cashier opens POS -> searches/scans/adds products to cart -> adjusts qty/discount/customer -> selects payment method (cash/card/split) and enters amount received -> completes sale (print or no-print) -> sale/cart/stock/payment records saved in DB -> receipt printed / cash drawer triggered / customer display updated.
**Key files:**
- `lib/presentation/screens/pos/pos_screen.dart`
- `lib/presentation/providers/sales_provider.dart`
- `lib/presentation/providers/payment_provider.dart`
- `lib/presentation/providers/product_provider.dart`
- `lib/presentation/providers/customer_provider.dart`
- `lib/presentation/providers/cash_drawer_coordinator.dart`
- `lib/data/models/sale.dart`
- `lib/data/models/cart_item.dart`
- `lib/data/models/held_bill.dart`
- `lib/data/database/database_service.dart` (sales/cart/held bill persistence)
- `lib/data/services/print_service.dart`
- `lib/data/services/windows_printer_service.dart`
- `lib/data/services/cash_drawer_service.dart`

## 4) Barcode scanning & scale-barcode flow
**Flow:** Scanner input is captured as keyboard/text events in POS/search fields -> barcode is matched to product (normal barcode) or parsed as scale barcode (weight/price-embedded code) -> matching product/weight is added to cart -> scale settings determine parsing rules.
**Key files:**
- `lib/presentation/screens/pos/pos_screen.dart`
- `lib/presentation/screens/inventory/inventory_screen.dart` (barcode-based product handling)
- `lib/data/services/barcode_scanner_service.dart`
- `lib/data/services/scale_barcode.dart`
- `lib/presentation/providers/settings_provider.dart` (scale barcode settings)
- `lib/presentation/providers/product_provider.dart`

## 5) Product / category / inventory management flow
**Flow:** Admin opens Inventory -> loads categories/products from DB -> can add/edit/delete products and categories, set prices/stock/barcodes/images -> stock health/filters/sort/search update UI -> cashier can view inventory in read-only mode.
**Key files:**
- `lib/presentation/screens/inventory/inventory_screen.dart`
- `lib/presentation/screens/inventory/stock_health_screen.dart`
- `lib/presentation/providers/product_provider.dart`
- `lib/presentation/providers/category_provider.dart`
- `lib/presentation/widgets/product_picker_dialog.dart`
- `lib/presentation/widgets/product_image.dart`
- `lib/data/models/product.dart`
- `lib/data/models/category.dart`
- `lib/data/database/database_service.dart`

## 6) Batch & expiry management flow
**Flow:** Products with batch/expiry data are stored as product batches -> batch screen lists batches and quantities -> expiry screen highlights near-expiry/expired items -> POS/stock logic uses batch-aware quantities where applicable.
**Key files:**
- `lib/presentation/screens/inventory/batch_management_screen.dart`
- `lib/presentation/screens/inventory/expiry_screen.dart`
- `lib/presentation/providers/batch_provider.dart`
- `lib/data/models/product_batch.dart`
- `lib/data/database/database_service.dart`

## 7) GRN (Goods Received Note) / stock receiving flow
**Flow:** User creates GRN for supplier/products received -> enters quantities/costs/received items -> GRN is saved -> stock/batch quantities increase accordingly -> records available for audit/reporting.
**Key files:**
- `lib/presentation/screens/inventory/grn_screen.dart`
- `lib/presentation/providers/grn_provider.dart`
- `lib/data/models/goods_received_note.dart`
- `lib/presentation/providers/product_provider.dart`
- `lib/presentation/providers/supplier_provider.dart`
- `lib/data/database/database_service.dart`

## 8) Purchase order flow
**Flow:** Admin creates purchase order for supplier/items -> PO saved with items/status -> PO can be viewed/managed -> used to plan/track purchasing and receiving.
**Key files:**
- `lib/presentation/screens/inventory/purchase_order_screen.dart`
- `lib/presentation/providers/purchase_order_provider.dart`
- `lib/data/models/purchase_order.dart`
- `lib/presentation/providers/supplier_provider.dart`
- `lib/data/database/database_service.dart`

## 9) Supplier & supplier payment/return flow
**Flow:** Admin manages supplier records -> records supplier payments/dues context -> processes supplier returns (including replacement/exchange cases) -> DB updates supplier/return/payment records and stock impacts where required.
**Key files:**
- `lib/presentation/screens/supplier/supplier_screen.dart`
- `lib/presentation/screens/supplier/supplier_returns_screen.dart`
- `lib/presentation/providers/supplier_provider.dart`
- `lib/data/models/supplier.dart`
- `lib/data/models/supplier_payment.dart`
- `lib/data/models/supplier_return.dart`
- `lib/data/database/database_service.dart`

## 10) Customer management flow
**Flow:** User adds/edits/searches customers -> selects customer in POS for a sale -> customer details/history association used by sales/refunds.
**Key files:**
- `lib/presentation/screens/admin/customer_management_screen.dart`
- `lib/presentation/providers/customer_provider.dart`
- `lib/data/models/customer.dart`
- `lib/presentation/screens/pos/pos_screen.dart`
- `lib/data/database/database_service.dart`

## 11) Refund / return flow
**Flow:** User opens refund/return screen -> selects original sale/items -> records refund/return details -> stock/finance records adjusted -> refund history stored for audit/reporting.
**Key files:**
- `lib/presentation/screens/refunds/refund_return_screen.dart`
- `lib/presentation/providers/refund_return_provider.dart`
- `lib/data/models/refund_return.dart`
- `lib/data/database/database_service.dart`
- `lib/presentation/screens/reports/bill_history_screen.dart` (bill lookup/supporting flow)

## 12) Wastage flow
**Flow:** User records wastage (damaged/expired/lost stock) with quantity/reason -> wastage entry saved -> stock reduced/adjusted -> visible in wastage screen and finance/stock reporting.
**Key files:**
- `lib/presentation/screens/inventory/wastage_management_screen.dart`
- `lib/presentation/providers/wastage_provider.dart`
- `lib/data/models/wastage.dart`
- `lib/data/database/database_service.dart`

## 13) Repack / production flow
**Flow:** Admin defines/uses repack-production rules to convert source stock into packed sellable units -> production record saved -> source/target stock adjusted.
**Key files:**
- `lib/presentation/screens/admin/repack_screen.dart`
- `lib/presentation/providers/repack_provider.dart`
- `lib/data/models/production.dart`
- `lib/data/models/recipe.dart`
- `lib/data/database/repack_production.dart`
- `lib/data/database/repack_crud.dart`
- `lib/data/database/database_service.dart`

## 14) Shopping bag / bundle flow
**Flow:** Shopping bags are managed as stock items/bundles -> quantities restocked/used/counted -> bags can be sold through POS like products -> profit/stock views updated.
**Key files:**
- `lib/presentation/screens/inventory/shopping_bag_screen.dart`
- `lib/presentation/widgets/product_picker_dialog.dart`
- `lib/data/models/shopping_bag.dart`
- `lib/data/database/database_service.dart`
- `lib/presentation/screens/pos/pos_screen.dart`

## 15) Reload / mobile top-up flow
**Flow:** User buys/loads reload credit (by network/batch/quota) -> sells reload to customer -> sale/profit/remaining quota updated -> records sync across terminals when LAN sync is active.
**Key files:**
- `lib/presentation/screens/reload_cards/reload_card_screen.dart`
- `lib/presentation/widgets/reload_sell_dialog.dart`
- `lib/presentation/providers/reload_provider.dart`
- `lib/presentation/providers/reload_card_provider.dart`
- `lib/presentation/providers/mobile_reload_provider.dart`
- `lib/data/models/reload_card.dart`
- `lib/data/database/database_service.dart`

## 16) Expenses / finance tracking flow
**Flow:** User records expenses (category/amount/date/note) -> expense saved in DB -> appears in expense list and dashboard/reports/cash-drawer calculations.
**Key files:**
- `lib/presentation/screens/reports/expense_management_screen.dart`
- `lib/presentation/providers/expense_provider.dart`
- `lib/data/models/expense.dart`
- `lib/data/database/database_service.dart`
- `lib/presentation/screens/dashboard/dashboard_screen.dart`

## 17) Reports / dashboard / profit & sales history flow
**Flow:** Providers query DB for sales, expenses, products, refunds, reloads etc. -> dashboard/report screens aggregate by date range -> show KPIs/charts/tables/history -> bills can be searched/reprinted and sales-by-day/profit views generated.
**Key files:**
- `lib/presentation/screens/dashboard/dashboard_screen.dart`
- `lib/presentation/screens/reports/reports_screen.dart`
- `lib/presentation/screens/reports/history_reports_panel.dart`
- `lib/presentation/screens/reports/bill_history_screen.dart`
- `lib/presentation/screens/reports/day_sales_screen.dart`
- `lib/presentation/widgets/profit_loss_panel.dart`
- `lib/presentation/widgets/date_range_filter_bar.dart`
- `lib/presentation/providers/reports_provider.dart`
- `lib/presentation/providers/profit_loss_provider.dart`
- `lib/presentation/providers/dashboard_range_controller.dart`
- `lib/presentation/providers/item_sales_provider.dart`
- `lib/data/database/database_service.dart`

## 18) Activity log / audit trail flow
**Flow:** Important actions write activity records (who/what/when/details) -> admin opens Activity Log screen -> filters/reviews audit entries.
**Key files:**
- `lib/presentation/screens/reports/activity_log_screen.dart`
- `lib/presentation/providers/activity_log_provider.dart`
- `lib/data/models/activity_log.dart`
- `lib/data/database/database_service.dart`

## 19) Backup / restore / cloud backup flow
**Flow:** Backup service creates local SQLite backup snapshots (manual/scheduled/startup/daily) -> backup screen lists/restores/cleans backups -> optional Google Drive / GitHub / local target upload -> restore replaces local DB (after app close/reopen flow).
**Key files:**
- `lib/presentation/screens/backup/backup_management_screen.dart`
- `lib/data/services/backup_service.dart`
- `lib/presentation/providers/settings_provider.dart`
- `lib/presentation/screens/settings/settings_screen.dart`
- `lib/main.dart` (startup/scheduled backup hooks)

## 20) LAN multi-terminal sync flow
**Flow:** Admin machine runs server mode (POS server/API/DB host) -> client machines discover/connect -> requests sync over LAN protocol -> stock/sales/reload data shared -> offline sales can be queued and pushed when connection returns.
**Key files:**
- `lib/data/services/network_sync.dart`
- `lib/data/services/pos_server.dart`
- `lib/data/services/pos_client.dart`
- `lib/data/services/pos_discovery.dart`
- `lib/data/services/pos_protocol.dart`
- `lib/data/services/stock_sync.dart`
- `lib/presentation/providers/network_provider.dart`
- `lib/presentation/screens/settings/settings_screen.dart`
- `lib/presentation/shell/app_top_bar.dart` (LAN status)

## 21) Supabase/cloud sync flow (phone-app/cloud integration)
**Flow:** Settings store Supabase URL/key/enabled state -> sync service pushes/reads configured data to Supabase project tables -> used for phone-app/cloud integration scenarios.
**Key files:**
- `lib/data/services/supabase_sync_service.dart`
- `lib/data/config/cloud_config.dart` (redacted placeholders in this public copy)
- `lib/presentation/screens/settings/settings_screen.dart`
- `lib/data/database/database_service.dart`

## 22) Customer display flow
**Flow:** POS runs main window and attaches the sales/cart listener -> the cashier can open the optional secondary customer display from the dashboard -> POS sends cart/totals/status updates through the display service/window channel -> customer screen renders live cart or idle promo/slideshow.
**Key files:**
- `lib/presentation/screens/pos/customer_display_screen.dart`
- `lib/data/services/customer_display_service.dart`
- `lib/data/services/display_service.dart`
- `lib/presentation/screens/pos/pos_screen.dart`
- `lib/main.dart`

## 23) Printing / receipt / cash drawer hardware flow
**Flow:** Sale/print action builds receipt data -> print service formats receipt (including logo/ESC-POS or Windows printer path) -> printer service sends output -> cash drawer service opens drawer on configured cash events.
**Key files:**
- `lib/data/services/print_service.dart`
- `lib/data/services/windows_printer_service.dart`
- `lib/data/services/cash_drawer_service.dart`
- `lib/presentation/providers/cash_drawer_coordinator.dart`
- `lib/presentation/screens/pos/pos_screen.dart`
- `lib/presentation/screens/settings/settings_screen.dart`

## 24) Settings / theme / voice / app shell UX
**Flow:** Settings provider loads/saves local preferences -> settings screen edits shop/printer/backup/network/sync/scale/theme/voice options -> theme provider applies light/dark theme -> shell provides sidebar/top bar/command palette navigation.
**Key files:**
- `lib/presentation/screens/settings/settings_screen.dart`
- `lib/presentation/providers/settings_provider.dart`
- `lib/presentation/providers/theme_provider.dart`
- `lib/presentation/providers/voice_greeting_provider.dart`
- `lib/presentation/theme/app_theme.dart`
- `lib/presentation/theme/app_colors.dart`
- `lib/presentation/theme/app_typography.dart`
- `lib/presentation/theme/app_tokens.dart`
- `lib/presentation/shell/app_sidebar.dart`
- `lib/presentation/shell/app_top_bar.dart`
- `lib/presentation/shell/command_palette.dart`
- `lib/presentation/screens/dashboard/home_screen.dart`
