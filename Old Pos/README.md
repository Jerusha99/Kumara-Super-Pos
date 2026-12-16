# Randil Grocery POS — UI Copy

This folder is a **copy of the user interface (presentation layer)** of the Randil Grocery POS system. It was created as a reference/backup of the app's screens, UI components, theme, state providers and visual assets.

> **Important:** No original project file was deleted, moved or edited. The source files in the main project remain exactly where they were. This folder is only a duplicate. It is not a standalone runnable app — it needs the rest of the Flutter project (`pubspec.yaml`, `main.dart`, data/database layer, packages, etc.) in order to build.

---

## 1. What is inside this folder

```
UI_Copy/
├── README.md                  ← this file
├── lib/
│   ├── presentation/          ← complete UI source (copied from the main project)
│   │   ├── screens/           ← all app screens, grouped by module
│   │   ├── shell/             ← sidebar, top bar and command palette
│   │   ├── components/        ← reusable design-system widgets
│   │   ├── widgets/           ← feature-specific reusable widgets
│   │   ├── theme/             ← colours, typography, tokens, money formatting
│   │   └── providers/         ← UI state / view models for each module
│   └── core/
│       ├── utils/ui_scaler.dart            ← responsive design-canvas scaling
│       └── transitions/slide_transition.dart ← page/slide transition effects
└── assets/
    ├── fonts/                 ← Inter font files (4 weights)
    └── images/                ← Randil Grocery logo PNG files
```

### Screens copied (`lib/presentation/screens/`)

| Module | Screens / files |
|---|---|
| Auth | `auth/login_screen.dart` |
| Dashboard | `dashboard/home_screen.dart`, `dashboard/dashboard_screen.dart` |
| Point of Sale | `pos/pos_screen.dart`, `pos/customer_display_screen.dart` |
| Inventory | `inventory/inventory_screen.dart`, `batch_management_screen.dart`, `expiry_screen.dart`, `grn_screen.dart`, `purchase_order_screen.dart`, `stock_health_screen.dart`, `shopping_bag_screen.dart`, `wastage_management_screen.dart` |
| Suppliers | `supplier/supplier_screen.dart`, `supplier/supplier_returns_screen.dart` |
| Customers | `admin/customer_management_screen.dart` |
| Production | `admin/repack_screen.dart` |
| Refunds | `refunds/refund_return_screen.dart` |
| Reload cards / mobile top-up | `reload_cards/reload_card_screen.dart` |
| Reports & finance | `reports/reports_screen.dart`, `history_reports_panel.dart`, `bill_history_screen.dart`, `day_sales_screen.dart`, `expense_management_screen.dart`, `activity_log_screen.dart` |
| Backup | `backup/backup_management_screen.dart` |
| Settings | `settings/settings_screen.dart` |

---

## 2. Features the system provides

These are the functions exposed by the copied UI. Admin and cashier accounts see different menus (role-based navigation).

**Platform foundation:** Windows desktop Flutter app (v2.1.0), local-first SQLite database with startup integrity/recovery logging, window management, and role-based login (admin / cashier).

**Navigation structure:** the admin shell has **20 screens** grouped as Dashboard; Sales (POS, Suppliers, Supplier Returns, Customers, Refunds); Inventory (Inventory, GRN, Batches, Expiry, Purchase Orders, Production, Shopping Bags); Finance (Expenses, Wastage, Reload, Reports, Sales by Day); System (Settings, Activity Log). The cashier shell has **11 screens** grouped as Dashboard; Sales (POS, Bills, Refunds); Inventory (Inventory, GRN, Expiry); Finance (Expenses, Reload, Wastage); Account (Profile). Cashiers deliberately do **not** see Sales by Day or Activity Log, and open Inventory in read-only mode.

### Dashboard & overview
- KPI cards for key shop figures (sales, profit, bills, stock, etc.).
- Date-range filtering and comparison with a previous period.
- Revenue trend chart, profit & loss panel and stock-health overview.
- Cash-drawer reconciliation (cash, card, refunds, expenses, supplier and reload effects).
- Top-selling / stock insight panels and quick navigation tiles.
- Live clock and quick navigation via a command palette (Ctrl+K style).

### Point of Sale / billing
- Product search and picker, barcode scanning, weighed-item scale-barcode parsing and no-barcode item handling.
- Cart, quantity/discount handling, held bills and reloading a held bill.
- Payment method selection (cash, card, split), amount-tendered entry and cash-drawer coordination.
- Keyboard/till workflow: Esc focuses search, Tab jumps to amount received, arrow keys navigate, F11 toggles fullscreen, with a bill-confirm guard.
- Customer selection/linking during a sale.
- Customer display screen for the shopper-facing monitor: live cart/totals, idle promo/slideshow, clock and animated branding.
- Receipt printing (thermal/ESC-POS/Windows printers), logo raster support and complete-sale-without-print flow.
- Refunds and returns with history.
- Mobile reload / top-up sale flow and reload-card management.
- Voice greeting/farewell (text-to-speech) support.

### Inventory & stock
- Product and category management.
- Batch management and expiry tracking.
- GRN (goods received note) entry.
- Purchase orders, supplier records and supplier payments.
- Supplier returns, including exchange/replacement handling.
- Wastage management.
- Repack / production (creating packed units from stock).
- Stock-health monitoring.
- Shopping-bag / bundle handling.

### Finance & reporting
- Expense management.
- Profit & loss reporting.
- Sales-by-day and bill history.
- General reports with history panels and date filters.
- Activity log / audit trail (admin only).
- Backup management screen with local backup listing, storage usage, restore and cleanup.

### Customers, settings & system
- Customer management.
- Shop settings: shop profile, printer selection, cash drawer, backup config, GitHub/local backup settings, LAN/network fields, Supabase cloud-sync settings, scale-barcode settings, appearance (light/dark theme), voice-greeting toggle and user-management entry points.
- Login with role separation (admin vs cashier menus).
- Local database backup/restore, startup/daily scheduled snapshots and cloud/Drive backup (as described in the project's backup documentation).
- LAN multi-terminal setup: admin terminal hosts the live database/API and other terminals connect to it; includes offline/queued sale push behavior when the server is unavailable.

---

## 3. Available UI materials / building blocks

### Reusable components (`lib/presentation/components/`)
| File | What it gives |
|---|---|
| `app_card.dart` | `AppCard` + `AppCardTone` — one shared card surface, radius, padding, shadow and hover style. |
| `app_data_table.dart` | `AppDataTable` / `AppTableColumn` — sortable table with pinned header, striped rows, numeric columns and empty states. |
| `kpi_card.dart` | `KpiCard` — headline metric card with trend chip, sparkline and secondary line. |
| `status_badge.dart` | `StatusBadge` / `StatusTone` — consistent pill badges for statuses, counts and payment methods. |
| `section_header.dart` | Section headings for dashboard/report panels. |
| `confirm_dialog.dart` | Shared confirmation dialog. |
| `app_states.dart` | Loading / empty / error state widgets used across screens. |
| `skeleton_loader.dart` | Skeleton loading placeholders. |

### Feature widgets (`lib/presentation/widgets/`)
- `custom_widgets.dart` — legacy/shared widgets (including `GroceryCard`) that delegate to the new design system.
- `product_picker_dialog.dart` — searchable product selection dialog.
- `payment_method_selector.dart` — cash / card / split payment UI.
- `product_image.dart` — product image display with fallback.
- `date_range_filter_bar.dart` — reusable date-range filter.
- `profit_loss_panel.dart` — profit & loss breakdown panel.
- `reload_sell_dialog.dart` — mobile reload / top-up sale dialog.
- `live_clock.dart` — live time display.
- `navigation.dart` — small navigation helpers.
- `storage_warning_widget.dart` — low-storage warning banner.

### Shell (`lib/presentation/shell/`)
- `app_sidebar.dart` — the navigation rail. Holds the single source of truth for admin/cashier labels, icons and screen groups; supports collapse/expand and asserts that every screen index is covered exactly once.
- `app_top_bar.dart` — page title, LAN-mode chip, stock/expiry alert bell, user chip and logout.
- `command_palette.dart` — keyboard-driven Ctrl+K command/search palette that navigates using the same screen labels as the sidebar.

### Theme & design tokens (`lib/presentation/theme/`)
- `app_colors.dart` — `AppColors` theme extension: brand green plus semantic success/warning/danger/info colours, neutral surfaces, text, chart, table and skeleton colours.
- `app_typography.dart` — `AppTypography` theme extension: the type scale, including tabular figures for money columns.
- `app_tokens.dart` — `AppSpacing`, `AppRadius`, `AppMotion`, `AppSizes`, `AppBreakpoints`, `AppType` — the shared spacing/radius/timing/layout rhythm.
- `app_theme.dart` — light/dark `ThemeData` assembly.
- `app_money.dart` — money formatting, compact/percent/trend helpers and Rs-prefix normalization.

### State providers (`lib/presentation/providers/`)
Providers for auth, products, categories, customers, suppliers, sales, payment/cart, GRN, batches, purchase orders, refunds/returns, expenses, wastage, repack/production, reload, reload cards, mobile reload, reports, profit & loss, item sales, dashboard range, activity log, no-barcode items, network, backup/settings/theme, voice greeting and cash-drawer coordination.

### Visual assets (`assets/`)
- **Fonts:** `Inter-Regular.ttf`, `Inter-Medium.ttf`, `Inter-SemiBold.ttf`, `Inter-Bold.ttf` (bundled so offline/LAN terminals render identically; all four support tabular figures).
- **Logos:** `assets/images/randil_logo.png` and `assets/images/Randil Grocery Logo.png`.
- **Icons:** Material Icons from Flutter (no extra icon font files).
- **Charts:** rendered with `fl_chart` (dependency declared in the main project's `pubspec.yaml`).
- **Product photos:** the main project also has an `Item Images/` folder with hundreds of product pictures (e.g. airtel, dialog, hutch, mobitel reload cards and grocery items). That is **product data**, not UI source, so it was **not copied** into this folder.
- **Related docs in the main project (not copied):** `docs/theme-migration-spec.md` and `docs/LOGIN_CREDENTIALS.md`. Build/distribution artifacts such as the APK files and installer scripts are also present there, but they are not UI source.

### UI infrastructure helpers
- `lib/core/utils/ui_scaler.dart` — scales the whole UI from a fixed 1536×864 design canvas so it fits small VGA panels up to 1920×1080+ touch terminals without clipping.
- `lib/core/transitions/slide_transition.dart` — PowerPoint-like slide/fade page transitions.

---

## 4. How to use this copy

- Treat it as an **inspection/reference copy** of the UI: you can browse, compare or restore screens/widgets from here without risking the live project files.
- Import paths inside the copied Dart files are unchanged, so if you want to use a file, copy it back into the matching location in the real project rather than running it from here.
- To rebuild the full application, use the original project root (which contains `pubspec.yaml`, `lib/main.dart`, the database/services layer, tests and build scripts).

---

## 5. Verification

- The copied `lib/presentation/` contains **81 files**, matching the source file-for-file (SHA-256 verified).
- `assets/images/` (2 files) and `assets/fonts/` (4 files) were also copied and verified.
- The original files in the main project were **not** deleted or edited when this folder was created.
