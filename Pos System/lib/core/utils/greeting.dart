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

/// The welcome spoken aloud: "Good morning, Nimal. Welcome to New Shop."
///
/// What is *said* differs from what is *written* — see [forSpeech].
String spokenWelcome(String name, String shopName, {int? hour}) {
  final greeting = greetingForHour(hour ?? DateTime.now().hour);
  final trimmedName = name.trim();
  final shop = shopName.trim().isEmpty ? 'New Shop' : shopName.trim();
  final buffer = StringBuffer(greeting);
  if (trimmedName.isNotEmpty) {
    buffer.write(', $trimmedName');
  }
  buffer.write('. Welcome to $shop.');
  return buffer.toString();
}

/// Returns a fresh, friendly tagline that rotates day by day so the welcome
/// Dynamic Island feels alive and never repetitive.
String dailyGreetingSubtitle(DateTime date) {
  const messages = <String>[
    'Wishing you a bright and productive day!',
    'Fresh shelves, happy customers — let’s go!',
    'Ready for a smooth checkout shift today.',
    'Every small sale builds a great day!',
    'Stay sharp and make today’s numbers shine.',
    'Halfway through the week — keep it rolling!',
    'Almost weekend — great energy at the till!',
    'Weekend rush mode: fast, friendly & accurate.',
    'Hope your day is calm, sunny, and successful.',
    'New day, new goals — welcome back!',
  ];
  final dayOfYear = date.difference(DateTime(date.year, 1, 1)).inDays;
  return messages[dayOfYear % messages.length];
}

/// Turns written text into its spoken form, left unchanged on screen.
///
/// Keeps the shop's configured name unchanged when it is spoken aloud.
String forSpeech(String text) => text;
