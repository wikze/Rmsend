import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:localsend_app/provider/control_plane/control_plane_client.dart';
import 'package:localsend_isolates/rust/api/crypto.dart' as rust_crypto;

/// Abstraction over secure storage so unit tests can use an in-memory map.
abstract class SecureKeyValueStore {
  Future<String?> read({required String key});
  Future<void> write({required String key, required String value});
  Future<void> delete({required String key});
}

/// Wraps `flutter_secure_storage` (Android Keystore / Windows DPAPI).
/// Device private keys are NEVER written to `settings.json` (SharedPreferences).
class FlutterSecureKeyValueStore implements SecureKeyValueStore {
  final FlutterSecureStorage _storage;

  FlutterSecureKeyValueStore({FlutterSecureStorage? storage})
    : _storage =
          storage ??
          const FlutterSecureStorage(
            aOptions: AndroidOptions(resetOnError: true),
            wOptions: WindowsOptions(),
          );

  @override
  Future<String?> read({required String key}) => _storage.read(key: key);

  @override
  Future<void> write({required String key, required String value}) => _storage.write(key: key, value: value);

  @override
  Future<void> delete({required String key}) => _storage.delete(key: key);
}

/// Generated Ed25519 device identity (PKCS#8 PEM private key, SPKI PEM public key).
class DeviceKeyPair {
  final String privateKeyPem;
  final String publicKeyPem;

  const DeviceKeyPair({required this.privateKeyPem, required this.publicKeyPem});
}

typedef GenerateKeyPairFunction = Future<DeviceKeyPair> Function();
typedef SignMessageFunction = Future<List<int>> Function(String privateKeyPem, List<int> message);

/// Stores and signs with the device's Ed25519 identity for a given server profile.
/// Each profile gets its own keypair so revoking/resetting one server never affects others.
class DeviceIdentityService {
  static const _skPrefix = 'rmsend.device.sk.';
  static const _pkPrefix = 'rmsend.device.pk.';
  static const _pendingPrefix = 'rmsend.device.pending.';

  final SecureKeyValueStore _store;
  final GenerateKeyPairFunction _generate;
  final SignMessageFunction _sign;

  DeviceIdentityService({
    required SecureKeyValueStore store,
    GenerateKeyPairFunction? generate,
    SignMessageFunction? sign,
  }) : _store = store,
       _generate = generate ?? _defaultGenerate,
       _sign = sign ?? _defaultSign;

  factory DeviceIdentityService.standard() {
    return DeviceIdentityService(store: FlutterSecureKeyValueStore());
  }

  static Future<DeviceKeyPair> _defaultGenerate() async {
    final pair = await rust_crypto.generateKeyPair();
    return DeviceKeyPair(privateKeyPem: pair.privateKey, publicKeyPem: pair.publicKey);
  }

  static Future<List<int>> _defaultSign(String privateKeyPem, List<int> message) {
    return rust_crypto.signMessage(privateKey: privateKeyPem, message: message);
  }

  SignBytesFunction get signer =>
      (privateKeyPem, message) => _sign(privateKeyPem, message);

  Future<DeviceKeyPair?> loadKeyPair(String profileId) async {
    final sk = await _store.read(key: '$_skPrefix$profileId');
    final pk = await _store.read(key: '$_pkPrefix$profileId');
    if (sk == null || pk == null || sk.isEmpty || pk.isEmpty) return null;
    return DeviceKeyPair(privateKeyPem: sk, publicKeyPem: pk);
  }

  /// Returns existing keypair, or generates and persists a new one in secure storage.
  Future<DeviceKeyPair> ensureKeyPair(String profileId) async {
    final existing = await loadKeyPair(profileId);
    if (existing != null) return existing;
    final created = await _generate();
    await _store.write(key: '$_skPrefix$profileId', value: created.privateKeyPem);
    await _store.write(key: '$_pkPrefix$profileId', value: created.publicKeyPem);
    return created;
  }

  /// Generates a fresh keypair (e.g. after revocation when re-applying).
  Future<DeviceKeyPair> regenerateKeyPair(String profileId) async {
    final created = await _generate();
    await _store.write(key: '$_skPrefix$profileId', value: created.privateKeyPem);
    await _store.write(key: '$_pkPrefix$profileId', value: created.publicKeyPem);
    return created;
  }

  Future<DeviceAuthCredentials> credentials(String profileId) async {
    final pair = await ensureKeyPair(profileId);
    final id = await readDeviceId(profileId);
    if (id == null) throw StateError('deviceId 尚未登记（请先完成设备注册或认领）');
    return DeviceAuthCredentials(deviceId: id, privateKeyPem: pair.privateKeyPem);
  }

  Future<DeviceAuthCredentials> credentialsFor(String profileId, String deviceId) async {
    final pair = await ensureKeyPair(profileId);
    return DeviceAuthCredentials(deviceId: deviceId, privateKeyPem: pair.privateKeyPem);
  }

  Future<String?> readDeviceId(String profileId) async {
    return _store.read(key: 'rmsend.device.id.$profileId');
  }

  Future<void> saveDeviceId(String profileId, String deviceId) async {
    await _store.write(key: 'rmsend.device.id.$profileId', value: deviceId);
  }

  Future<void> clearIdentity(String profileId) async {
    await _store.delete(key: '$_skPrefix$profileId');
    await _store.delete(key: '$_pkPrefix$profileId');
    await _store.delete(key: 'rmsend.device.id.$profileId');
    await clearPending(profileId);
  }

  Future<void> savePending(
    String profileId, {
    required String requestId,
    required String verificationCode,
    required int expiresAt,
    required String publicKeyPem,
  }) async {
    await _store.write(
      key: '$_pendingPrefix$profileId',
      value: jsonEncode({
        'requestId': requestId,
        'verificationCode': verificationCode,
        'expiresAt': expiresAt,
        'publicKey': publicKeyPem,
      }),
    );
  }

  Future<Map<String, dynamic>?> loadPending(String profileId) async {
    final raw = await _store.read(key: '$_pendingPrefix$profileId');
    if (raw == null || raw.isEmpty) return null;
    try {
      final m = jsonDecode(raw);
      return m is Map<String, dynamic> ? m : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> clearPending(String profileId) => _store.delete(key: '$_pendingPrefix$profileId');
}
