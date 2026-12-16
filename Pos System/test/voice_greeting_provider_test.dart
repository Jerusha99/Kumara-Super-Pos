import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:new_shop_pos/presentation/providers/voice_greeting_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('flutter_tts');
  var methodCalls = 0;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    methodCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
      methodCalls++;
      return 1;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('does not call the unstable Windows speech plugin', () async {
    final provider = VoiceGreetingProvider();

    await provider.greet('Welcome');
    await provider.sayAndWait('Goodbye');
    await provider.stop();

    expect(methodCalls, 0);
    expect(provider.isAvailable, isFalse);
  });
}
