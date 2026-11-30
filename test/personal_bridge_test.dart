import 'package:fluffychat/utils/personal_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses bridgev2 list-logins reply', () {
    const reply =
        '\n* `491701234567` (+49 170 1234567) - `CONNECTED`\n* `4930123` (Work) - `TRANSIENT_DISCONNECT`';
    final logins = BridgeBotChat.parseLogins(reply);
    expect(logins.length, 2);
    expect(logins[0].id, '491701234567');
    expect(logins[0].state, 'CONNECTED');
    expect(logins[0].name, '+49 170 1234567');
    expect(logins[1].name, 'Work');
    expect(logins[1].state, 'TRANSIENT_DISCONNECT');
  });

  test('no logins', () {
    expect(BridgeBotChat.parseLogins("You're not logged in"), isEmpty);
    expect(BridgeBotChat.parseLogins(null), isEmpty);
  });

  test('a bridge shared by a family member', () {
    const own = WhatsAppBridgeConfig(
      mode: 'own',
      ownBot: '@wa07bot:tjena.eu',
      slot: 'wa07',
    );
    expect(own.usesShared, isFalse);
    final shared = own.copyWith(sharedBy: '@alice:tjena.eu');
    expect(shared.usesOwn, isTrue);
    expect(shared.usesShared, isTrue);
    expect(shared.copyWith(mode: 'server').usesShared, isFalse);
    // Kept while switching, gone when the own/shared bridge is cleared.
    expect(
      shared.copyWith(offlineNotifyMinutes: 60).sharedBy,
      '@alice:tjena.eu',
    );
    expect(shared.copyWith(clearOwn: true).sharedBy, isNull);
    expect(shared.copyWith(clearShared: true).sharedBy, isNull);
    expect(shared.copyWith(clearShared: true).ownBot, '@wa07bot:tjena.eu');
  });

  test('bridge status names its owner', () {
    final st = OwnBridgeStatus.fromJson({
      'slot': 'wa07',
      'bot_mxid': '@wa07bot:tjena.eu',
      'owner': '@alice:tjena.eu',
      'connected': true,
    });
    expect(st.owner, '@alice:tjena.eu');
    expect(st.connected, isTrue);
    expect(OwnBridgeStatus.fromJson({}).owner, '');
  });
}
