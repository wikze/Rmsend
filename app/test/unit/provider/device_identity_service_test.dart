import 'dart:convert';

import 'package:localsend_app/provider/control_plane/device_identity_service.dart';
import 'package:test/test.dart';

class InMemorySecureKeyValueStore implements SecureKeyValueStore {
  final Map<String, String> data = {};
  final List<String> writtenKeys = [];
  final List<String> deletedKeys = [];

  @override
  Future<String?> read({required String key}) async => data[key];

  @override
  Future<void> write({required String key, required String value}) async {
    writtenKeys.add(key);
    data[key] = value;
  }

  @override
  Future<void> delete({required String key}) async {
    deletedKeys.add(key);
    data.remove(key);
  }
}

void main() {
  late InMemorySecureKeyValueStore store;
  late int generateCalls;
  late List<String> signCallsPem;
  late List<List<int>> signCallsMsg;

  DeviceIdentityService buildService() {
    return DeviceIdentityService(
      store: store,
      generate: () async {
        generateCalls++;
        return DeviceKeyPair(
          privateKeyPem: '-----BEGIN PRIVATE KEY-----\nSK-$generateCalls\n-----END PRIVATE KEY-----',
          publicKeyPem: '-----BEGIN PUBLIC KEY-----\nPK-$generateCalls\n-----END PUBLIC KEY-----',
        );
      },
      sign: (pem, message) async {
        signCallsPem.add(pem);
        signCallsMsg.add(message);
        return [pem.length % 256, message.length % 256];
      },
    );
  }

  setUp(() {
    store = InMemorySecureKeyValueStore();
    generateCalls = 0;
    signCallsPem = [];
    signCallsMsg = [];
  });

  test('ensureKeyPair generates once, stores sk/pk in SecureKeyValueStore, reuses on second call', () async {
    final svc = buildService();
    final p1First = await svc.ensureKeyPair('profile-A');
    expect(generateCalls, 1);
    expect(p1First.privateKeyPem, contains('SK-1'));
    expect(store.data['rmsend.device.sk.profile-A'], p1First.privateKeyPem);
    expect(store.data['rmsend.device.pk.profile-A'], p1First.publicKeyPem);

    final p1Second = await svc.ensureKeyPair('profile-A');
    expect(generateCalls, 1, reason: 'second ensureKeyPair must reuse existing keypair');
    expect(p1Second.privateKeyPem, p1First.privateKeyPem);
    expect(p1Second.publicKeyPem, p1First.publicKeyPem);

    // Different profile gets its own independent keypair
    final p2 = await svc.ensureKeyPair('profile-B');
    expect(generateCalls, 2);
    expect(p2.privateKeyPem, isNot(p1First.privateKeyPem));

    // Private keys never appear in non-sk keys
    for (final entry in store.data.entries) {
      if (!entry.key.startsWith('rmsend.device.sk.')) {
        expect(entry.value, isNot(contains('PRIVATE KEY')), reason: 'private key leaked into key ${entry.key}');
      }
    }
  });

  test('loadKeyPair returns null on missing or partial entry and ensureKeyPair regenerates', () async {
    final svc = buildService();
    expect(await svc.loadKeyPair('p'), isNull);

    await store.write(key: 'rmsend.device.sk.p', value: 'orphan-sk');
    expect(await svc.loadKeyPair('p'), isNull, reason: 'missing public key means incomplete pair');

    final created = await svc.ensureKeyPair('p');
    expect(generateCalls, 1);
    expect(created.privateKeyPem, isNot('orphan-sk'));
  });

  test('regenerateKeyPair produces fresh keypair and overwrites stored keys', () async {
    final svc = buildService();
    final first = await svc.ensureKeyPair('p');
    final next = await svc.regenerateKeyPair('p');
    expect(generateCalls, 2);
    expect(next.privateKeyPem, isNot(first.privateKeyPem));
    expect(store.data['rmsend.device.sk.p'], next.privateKeyPem);
    expect(store.data['rmsend.device.pk.p'], next.publicKeyPem);
  });

  test('saveDeviceId / readDeviceId / credentials / credentialsFor and StateError when unregistered', () async {
    final svc = buildService();
    expect(await svc.readDeviceId('p1'), isNull);
    await expectLater(svc.credentials('p1'), throwsA(isA<StateError>()));

    await svc.saveDeviceId('p1', 'dev-777');
    expect(await svc.readDeviceId('p1'), 'dev-777');
    expect(store.data['rmsend.device.id.p1'], 'dev-777');

    final cred = await svc.credentials('p1');
    expect(cred.deviceId, 'dev-777');
    expect(cred.privateKeyPem, contains('PRIVATE KEY'));

    // credentialsFor uses explicit deviceId without needing saved deviceId
    final explicit = await svc.credentialsFor('p-no-id', 'dev-explicit');
    expect(explicit.deviceId, 'dev-explicit');
    expect(explicit.privateKeyPem, isNotEmpty);
    expect(await svc.readDeviceId('p-no-id'), isNull);
  });

  test('signer getter delegates to injected sign callback without rust_crypto', () async {
    final svc = buildService();
    final pair = await svc.ensureKeyPair('p');
    final out = await svc.signer(pair.privateKeyPem, [104, 105]);
    expect(out, [pair.privateKeyPem.length % 256, 2]);
    expect(signCallsPem.single, pair.privateKeyPem);
    expect(signCallsMsg.single, [104, 105]);
  });

  test('savePending / loadPending / clearPending JSON round-trip and corrupt handling', () async {
    final svc = buildService();
    expect(await svc.loadPending('p'), isNull);

    await svc.savePending(
      'p',
      requestId: 'req-42',
      verificationCode: '135790',
      expiresAt: 1700000999,
      publicKeyPem: 'PUB-PEM-CONTENT',
    );
    expect(store.data.containsKey('rmsend.device.pending.p'), isTrue);
    final rawMap = jsonDecode(store.data['rmsend.device.pending.p']!) as Map<String, dynamic>;
    expect(rawMap['requestId'], 'req-42');
    expect(rawMap['verificationCode'], '135790');
    expect(rawMap['expiresAt'], 1700000999);
    expect(rawMap['publicKey'], 'PUB-PEM-CONTENT');

    final loaded = await svc.loadPending('p');
    expect(loaded, isNotNull);
    expect(loaded!['requestId'], 'req-42');
    expect(loaded['verificationCode'], '135790');
    expect(loaded['expiresAt'], 1700000999);
    expect(loaded['publicKey'], 'PUB-PEM-CONTENT');

    // Corrupted JSON or non-map JSON returns null gracefully
    await store.write(key: 'rmsend.device.pending.p', value: '{broken json');
    expect(await svc.loadPending('p'), isNull);
    await store.write(key: 'rmsend.device.pending.p', value: '[1,2,3]');
    expect(await svc.loadPending('p'), isNull);

    await svc.clearPending('p');
    expect(store.data.containsKey('rmsend.device.pending.p'), isFalse);
    expect(await svc.loadPending('p'), isNull);
  });

  test('clearIdentity deletes sk/pk/deviceId/pending for target profile and leaves others untouched', () async {
    final svc = buildService();
    await svc.ensureKeyPair('p-clear');
    await svc.ensureKeyPair('p-keep');
    await svc.saveDeviceId('p-clear', 'dev-clear');
    await svc.saveDeviceId('p-keep', 'dev-keep');
    await svc.savePending('p-clear', requestId: 'r1', verificationCode: '111', expiresAt: 999, publicKeyPem: 'pk1');
    await svc.savePending('p-keep', requestId: 'r2', verificationCode: '222', expiresAt: 888, publicKeyPem: 'pk2');

    await svc.clearIdentity('p-clear');

    expect(store.data.containsKey('rmsend.device.sk.p-clear'), isFalse);
    expect(store.data.containsKey('rmsend.device.pk.p-clear'), isFalse);
    expect(store.data.containsKey('rmsend.device.id.p-clear'), isFalse);
    expect(store.data.containsKey('rmsend.device.pending.p-clear'), isFalse);
    expect(await svc.loadKeyPair('p-clear'), isNull);
    expect(await svc.loadPending('p-clear'), isNull);

    expect(store.data.containsKey('rmsend.device.sk.p-keep'), isTrue);
    expect(store.data['rmsend.device.id.p-keep'], 'dev-keep');
    expect((await svc.loadPending('p-keep'))!['requestId'], 'r2');
    expect(store.data.keys.every((k) => k.startsWith('rmsend.device.') && !k.endsWith('p-clear')), isTrue);
  });
}
