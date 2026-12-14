// One source of truth for the app's greeting text.
//
// Previously each screen carried its own copy, so the launch banner said
// "Good morning, Admin" (addressing the person by role) while the cashier hero
// said "Good Morning" and the dashboard built "Good ${morning}". They are now
// all built from these functions, with one capitalisation and the person's
// real name.

/// Time-accurate greeting for a 24-hour clock [hour].
///
/// 05:00–11:59 morning, 12:00–16:59 afternoon, 17:00–04:59 evening.
String greetingForHour(int hour) {
  if (hour >= 5 && hour < 12) return 'Good morning';
  if (hour >= 12 && hour < 17) return 'Good afternoon';
  return 'Good evening';
}

/// "Good morning, Nimal" — or the plain greeting when [name] is blank.
///
/// [name] is the person's real name, never a role label: addressing the user
/// as "Admin" / "Cashier" is what made the old banner read as unprofessional.
String greetingWithName(String name, {int? hour}) {
  final greeting = greetingForHour(hour ?? DateTime.now().hour);
  final trimmed = name.trim();
  return trimmed.isEmpty ? greeting : '$greeting, $trimmed';
}

/// The welcome spoken aloud: "Good morning, Nimal. Welcome to Randil Grocery."
///
/// What is *said* differs from what is *written* — see [forSpeech].
String spokenWelcome(String name, String shopName, {int? hour}) {
  final greeting = greetingForHour(hour ?? DateTime.now().hour);
  final trimmedName = name.trim();
  final shop = shopName.trim().isEmpty ? 'Randil Grocery' : shopName.trim();
  final buffer = StringBuffer(greeting);
  if (trimmedName.isNotEmpty) {
    buffer.write(', $trimmedName');
  }
  buffer.write('. Welcome to $shop.');
  return buffer.toString();
}

/// Turns written text into its spoken form, left unchanged on screen.
///
/// The shop is written **"Randil"** but said as two words — **"Ran Dil"** — so
/// the voice reads the name the way the shopkeeper says it. Nothing displayed
/// in the app is altered; only the text handed to the speech engine.
String forSpeech(String text) =>
    text.replaceAll(RegExp('randil', caseSensitive: false), 'Ran Dil');
