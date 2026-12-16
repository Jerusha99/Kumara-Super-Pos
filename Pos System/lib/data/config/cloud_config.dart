/// Default Supabase project used by the POS + phone app.
///
/// The Cloud Sync settings screen is pre-filled with these values, so a shop
/// only has to run `docs/supabase_schema.sql` in the Supabase SQL Editor and
/// press "Save & Sync Now".
class CloudConfig {
  CloudConfig._();

  // Redacted in this public UI/flow copy. Configure in app settings or
  // replace with your own Supabase project values in a private build.
  static const String url = '<YOUR_SUPABASE_URL>';
  static const String anonKey = '<YOUR_SUPABASE_ANON_KEY>';
  static const String shopId = 'new-shop';
}
