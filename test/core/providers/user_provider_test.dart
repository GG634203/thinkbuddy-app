import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/providers/user_provider.dart';

import '../../support/business_preferences_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late BusinessPreferencesTestHarness harness;
  late BusinessPreferencesTestSession session;

  setUp(() async {
    harness = await BusinessPreferencesTestHarness.create();
    session = await harness.open();
  });

  tearDown(() => harness.dispose());

  Future<UserProvider> loadUser() async {
    final user = UserProvider(preferences: session.preferences);
    // UserProvider loads preferences from its constructor without exposing the
    // future, so let the pending load finish before asserting.
    await pumpEventQueue();
    return user;
  }

  group('UserProvider account name', () {
    test('account name replaces the localized default', () async {
      final user = await loadUser();
      user.setDefaultNameIfUnset('用户');
      expect(user.name, '用户');

      user.setAccountName('alice');
      expect(user.name, 'alice');
    });

    test('a custom name wins over later account names', () async {
      final user = await loadUser();
      user.setDefaultNameIfUnset('用户');
      user.setAccountName('alice');
      await user.setName('小明');

      user.setAccountName('bob');
      expect(user.name, '小明');
    });

    test('clearing the account name restores the localized default', () async {
      final user = await loadUser();
      user.setDefaultNameIfUnset('用户');
      user.setAccountName('alice');

      user.clearAccountName();
      expect(user.name, '用户');
    });

    test('account names are not persisted and can switch accounts', () async {
      final user = await loadUser();
      user.setAccountName('alice');
      expect(session.preferences.getString('user_name'), isNull);

      user.setAccountName('bob');
      expect(user.name, 'bob');
    });

    test('a persisted custom name survives a restart', () async {
      final first = await loadUser();
      await first.setName('小明');

      final second = await loadUser();
      second.setDefaultNameIfUnset('用户');
      second.setAccountName('alice');
      expect(second.name, '小明');
    });
  });
}
