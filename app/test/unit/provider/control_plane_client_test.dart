import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:localsend_app/provider/control_plane/control_plane_client.dart';
import 'package:test/test.dart';

class _CapturedRequest {
  final String method;
  final String rawPath;
  final String path;
  final Map<String, String> headers;
  final List<int> bodyBytes;

  _CapturedRequest({
    required this.method,
    required this.rawPath,
    required this.path,
    required this.headers,
    required this.bodyBytes,
  });
}

void main() {
  const emptySha256 = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
  final fakeSig = List<int>.generate(64, (i) => i);

  group('canonical message builders', () {
    test('buildControlAuthMessage fixed vector for GET /rmsend/v1/sync empty body', () {
      final msg = buildControlAuthMessage(method: 'GET', path: '/rmsend/v1/sync', bodyBytes: const [], timestampSecs: 1700000000);
      expect(msg, 'rmsend-auth-v1\nGET\n/rmsend/v1/sync\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\n1700000000');
    });

    test('buildControlAuthMessage non-empty body uses real sha256 hex', () {
      final body = utf8.encode('{"name":"abc"}');
      final expectedHash = crypto.sha256.convert(body).toString();
      final msg = buildControlAuthMessage(method: 'POST', path: '/rmsend/v1/channels', bodyBytes: body, timestampSecs: 1700000001);
      expect(msg, 'rmsend-auth-v1\nPOST\n/rmsend/v1/channels\n$expectedHash\n1700000001');

      final fromHash = buildControlAuthMessageFromHash(
        method: 'POST',
        path: '/rmsend/v1/channels',
        bodySha256Hex: expectedHash,
        timestampSecs: 1700000001,
      );
      expect(fromHash, msg);
    });

    test('buildApprovalMessage trims code and preserves exact line order', () {
      final msg = buildApprovalMessage(
        serverId: 'srv-1',
        requestId: 'req-7',
        code: ' 123456 ',
        targetPublicKeyPem: '-----BEGIN PUBLIC KEY-----\nabc\n-----END PUBLIC KEY-----',
      );
      expect(msg, 'rmsend-approve-v1\nsrv-1\nreq-7\n123456\n-----BEGIN PUBLIC KEY-----\nabc\n-----END PUBLIC KEY-----');
    });

    test('base64UrlNoPad strips padding and uses url-safe alphabet', () {
      expect(base64UrlNoPad([0xfb, 0xff]), '-_8');
      expect(base64UrlNoPad([1]), 'AQ');
      expect(base64UrlNoPad([]), '');
    });
  });

  group('ControlApiException & model parsing', () {
    test('ControlApiException flags and helpers', () {
      final revokedByCode = ControlApiException(statusCode: 403, code: 'device_revoked', message: 'revoked');
      expect(revokedByCode.isDeviceRevoked, isTrue);

      final forbidden = ControlApiException(statusCode: 403, code: 'forbidden', message: 'no');
      expect(forbidden.isDeviceRevoked, isTrue);

      final lastOwner = ControlApiException(statusCode: 403, code: 'last_owner', message: 'owner');
      expect(lastOwner.isDeviceRevoked, isFalse);

      final ahead = ControlApiException(statusCode: 409, code: 'revision_ahead', message: 'ahead');
      expect(ahead.resetRequired, isTrue);
      expect(ahead.conflictChannel, isNull);
    });

    test('CapabilityDocument defaults and claimOpen', () {
      final open = CapabilityDocument.fromJson({
        'serverId': 's1',
        'apiVersion': 1,
        'claim': 'open',
        'relayMaxBytes': 1024,
        'capabilities': {'sync': true},
      });
      expect(open.claimOpen, isTrue);
      expect(open.relayMaxBytes, 1024);
      expect(open.capabilities['sync'], isTrue);

      final minimal = CapabilityDocument.fromJson({'serverId': 's1', 'apiVersion': 1});
      expect(minimal.claim, 'closed');
      expect(minimal.claimOpen, isFalse);
      expect(minimal.relayMaxBytes, 0);
    });
  });

  group('ControlPlaneClient against loopback HttpServer', () {
    late HttpServer server;
    late String baseUrl;
    late List<_CapturedRequest> requests;
    late List<String> signedCanonicals;
    late List<String> signedPemKeys;
    late ControlPlaneClient client;
    late Future<Map<String, dynamic>> Function(_CapturedRequest req) responder;

    const creds = DeviceAuthCredentials(deviceId: 'dev-123', privateKeyPem: 'PRIVATE-PEM');

    setUp(() async {
      requests = [];
      signedCanonicals = [];
      signedPemKeys = [];
      responder = (req) async => {'ok': true};
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((HttpRequest r) async {
        final bodyBytes = <int>[];
        await for (final chunk in r) {
          bodyBytes.addAll(chunk);
        }
        final lowerHeaders = <String, String>{};
        r.headers.forEach((name, values) {
          lowerHeaders[name.toLowerCase()] = values.join(',');
        });
        final captured = _CapturedRequest(
          method: r.method,
          rawPath: r.requestedUri.path + (r.requestedUri.query.isEmpty ? '' : '?${r.requestedUri.query}'),
          path: r.requestedUri.path,
          headers: lowerHeaders,
          bodyBytes: bodyBytes,
        );
        requests.add(captured);

        final responseMap = await responder(captured);
        final status = (responseMap.remove('__status') as int?) ?? 200;
        r.response.statusCode = status;
        r.response.headers.contentType = ContentType.json;
        r.response.write(jsonEncode(responseMap));
        await r.response.close();
      });

      client = ControlPlaneClient(
        entryUrl: baseUrl,
        signer: (pem, message) async {
          signedPemKeys.add(pem);
          signedCanonicals.add(utf8.decode(message));
          return fakeSig;
        },
      );
    });

    tearDown(() async {
      client.close(force: true);
      await server.close(force: true);
    });

    test('registerDevice sends name/platform/publicKey/claimCode and parses active & pending', () async {
      responder = (req) async {
        final body = jsonDecode(utf8.decode(req.bodyBytes)) as Map<String, dynamic>;
        expect(req.method, 'POST');
        expect(req.path, '/rmsend/v1/device/register');
        expect(body['name'], 'My Laptop');
        expect(body['platform'], 'windows');
        expect(body['publicKey'], 'PUB-KEY-PEM');
        expect(body.containsKey('claimCode'), body['claimCode'] != null);
        if (body.containsKey('claimCode')) {
          return {'status': 'active', 'role': 'owner', 'deviceId': 'dev-owner', 'serverId': 'srv-1'};
        }
        return {
          'status': 'pending',
          'role': 'owner',
          'deviceId': '',
          'serverId': 'srv-1',
          'requestId': 'req-9',
          'verificationCode': '482910',
          'expiresAt': 1700003600,
        };
      };

      final active = await client.registerDevice(name: 'My Laptop', platform: 'windows', publicKeyPem: 'PUB-KEY-PEM', claimCode: '  CLAIM-X  ');
      expect(active.isActive, isTrue);
      expect(active.isPending, isFalse);
      expect(active.deviceId, 'dev-owner');
      expect(active.serverId, 'srv-1');
      final body1 = jsonDecode(utf8.decode(requests[0].bodyBytes)) as Map<String, dynamic>;
      expect(body1['claimCode'], 'CLAIM-X');
      expect(requests[0].headers.containsKey('x-rmsend-signature'), isFalse);

      final pending = await client.registerDevice(name: 'My Laptop', platform: 'windows', publicKeyPem: 'PUB-KEY-PEM');
      expect(pending.isPending, isTrue);
      expect(pending.requestId, 'req-9');
      expect(pending.verificationCode, '482910');
      expect(pending.expiresAt, 1700003600);
      final body2 = jsonDecode(utf8.decode(requests[1].bodyBytes)) as Map<String, dynamic>;
      expect(body2.containsKey('claimCode'), isFalse);
      expect(signedCanonicals, isEmpty, reason: 'registerDevice is unauthenticated');
    });

    test('non-2xx throws ControlApiException with parsed extra/currentRevision/resetRequired', () async {
      responder = (req) async {
        final scenario = req.headers['x-test-scenario'] ?? '';
        // Use request body name to select error case
        final body = req.bodyBytes.isEmpty ? <String, dynamic>{} : jsonDecode(utf8.decode(req.bodyBytes)) as Map<String, dynamic>;
        final mode = (body['name'] as String?) ?? scenario;
        if (req.method == 'POST' && req.path == '/rmsend/v1/device/register') {
          if (mode == '401') {
            return {'__status': 401, 'error': 'invalid_signature', 'message': 'bad sig'};
          }
          if (mode == '403') {
            return {'__status': 403, 'error': 'device_revoked', 'message': 'device revoked'};
          }
          if (mode == '409') {
            return {
              '__status': 409,
              'error': 'revision_conflict',
              'message': 'revision mismatch',
              'currentRevision': 17,
              'resetRequired': true,
              'channel': {'channelId': 'c1', 'revision': 17},
            };
          }
        }
        return {'__status': 401, 'error': 'unauthorized'};
      };

      try {
        await client.registerDevice(name: '401', platform: 'linux', publicKeyPem: 'pk');
        fail('expected ControlApiException');
      } on ControlApiException catch (e) {
        expect(e.statusCode, 401);
        expect(e.code, 'invalid_signature');
        expect(e.message, 'bad sig');
        expect(e.isDeviceRevoked, isFalse);
      }

      try {
        await client.registerDevice(name: '403', platform: 'linux', publicKeyPem: 'pk');
        fail('expected ControlApiException');
      } on ControlApiException catch (e) {
        expect(e.statusCode, 403);
        expect(e.code, 'device_revoked');
        expect(e.isDeviceRevoked, isTrue);
      }

      try {
        await client.registerDevice(name: '409', platform: 'linux', publicKeyPem: 'pk');
        fail('expected ControlApiException');
      } on ControlApiException catch (e) {
        expect(e.statusCode, 409);
        expect(e.code, 'revision_conflict');
        expect(e.currentRevision, 17);
        expect(e.resetRequired, isTrue);
        expect(e.conflictChannel, {'channelId': 'c1', 'revision': 17});
      }
    });

    test('getSync signs path without query, sends GET headers without nonce, parses SyncResponse', () async {
      responder = (_) async => {
        'serverId': 'srv-42',
        'revision': 9,
        'reset': false,
        'entryUrl': 'https://example.com',
        'wsUrl': 'wss://example.com/rmsend/v1/ws',
        'channels': [
          {'channelId': 'c1', 'name': 'Room 1', 'password': 'pw1', 'keyVersion': 3, 'revision': 9, 'createdAt': 100, 'updatedAt': 200},
          {'channelId': 'c-del', 'name': 'Gone', 'password': '', 'deletedAt': 500, 'revision': 8},
        ],
        'tombstones': [
          {'channelId': 't1', 'deletedAt': 1000},
          {'channelId': 't2'},
          'not-a-map',
          {'noChannelId': 1},
        ],
        'events': [
          {
            'seq': 21,
            'revision': 9,
            'op': 'channel.updated',
            'channelId': 'c1',
            'payload': {'name': 'Room 1', 'keyVersion': 3},
          },
          {
            'seq': 22,
            'revision': 10,
            'op': 'server.entry',
            'payload': {'entryUrl': 'https://new.example.com'},
          },
        ],
      };

      final sync = await client.getSync(creds: creds, since: 5);
      expect(requests.single.method, 'GET');
      expect(requests.single.rawPath, '/rmsend/v1/sync?since=5');
      expect(requests.single.path, '/rmsend/v1/sync');

      final h = requests.single.headers;
      expect(h['x-rmsend-device'], 'dev-123');
      expect(h['x-rmsend-timestamp'], isNotNull);
      expect(h['x-rmsend-signature'], base64UrlNoPad(fakeSig));
      expect(h.containsKey('x-rmsend-nonce'), isFalse);
      expect(requests.single.bodyBytes, isEmpty);

      expect(signedCanonicals, hasLength(1));
      final expectedCanonical = 'rmsend-auth-v1\nGET\n/rmsend/v1/sync\n$emptySha256\n${h['x-rmsend-timestamp']}';
      expect(signedCanonicals.single, expectedCanonical);
      expect(signedPemKeys.single, creds.privateKeyPem);

      expect(sync.serverId, 'srv-42');
      expect(sync.revision, 9);
      expect(sync.reset, isFalse);
      expect(sync.tombstoneChannelIds, ['t1', 't2']);
      expect(sync.channels, hasLength(2));
      expect(sync.channels[0].password, 'pw1');
      expect(sync.channels[0].keyVersion, 3);
      expect(sync.channels[1].isDeleted, isTrue);
      expect(sync.events, hasLength(2));
      expect(sync.events[0].seq, 21);
      expect(sync.events[0].revision, 9);
      expect(sync.events[0].op, 'channel.updated');
      expect(sync.events[0].channelId, 'c1');
      expect(sync.events[0].payload['name'], 'Room 1');
      expect(sync.events[1].channelId, isNull);
    });

    test('createChannel POST has nonce and signs exact JSON body', () async {
      responder = (_) async => {
        'revision': 5,
        'channel': {'channelId': 'ch-new', 'name': 'New Ch', 'password': 'p1', 'keyVersion': 1, 'revision': 5},
      };

      final res = await client.createChannel(creds: creds, name: '  New Ch  ', password: 'p1');
      expect(res.revision, 5);
      expect(res.channel.channelId, 'ch-new');
      expect(res.channel.name, 'New Ch');

      final req = requests.single;
      final nonce = req.headers['x-rmsend-nonce'];
      expect(nonce, isNotNull);
      expect(nonce, isNotEmpty);
      final rawBodyHash = crypto.sha256.convert(req.bodyBytes).toString();
      expect(signedCanonicals.single, 'rmsend-auth-v1\nPOST\n/rmsend/v1/channels\n$rawBodyHash\n${req.headers['x-rmsend-timestamp']}');
    });

    test('updateChannel sends PATCH with If-Match and nonce', () async {
      responder = (_) async => {
        'revision': 8,
        'changed': true,
        'channel': {'channelId': 'ch-1', 'name': 'Renamed', 'password': 'p1', 'keyVersion': 2, 'revision': 8},
      };

      final res = await client.updateChannel(creds: creds, channelId: 'ch-1', ifMatch: 7, name: 'Renamed', rotate: true);
      expect(res.changed, isTrue);
      expect(res.revision, 8);
      expect(res.channel.keyVersion, 2);

      final req = requests.single;
      expect(req.method, 'PATCH');
      expect(req.path, '/rmsend/v1/channels/ch-1');
      expect(req.headers['if-match'], '7');
      expect(req.headers['x-rmsend-nonce'], isNotNull);
      final rawBodyHash = crypto.sha256.convert(req.bodyBytes).toString();
      expect(signedCanonicals.single, 'rmsend-auth-v1\nPATCH\n/rmsend/v1/channels/ch-1\n$rawBodyHash\n${req.headers['x-rmsend-timestamp']}');
    });

    test('deleteChannel passes raw body bytes (with UTF-8 confirm_name and If-Match) to signer', () async {
      responder = (_) async => {'ok': true};

      await client.deleteChannel(creds: creds, channelId: 'ch-9', ifMatch: 12, confirmName: '重要房间');
      final req = requests.single;
      expect(req.method, 'DELETE');
      expect(req.headers['if-match'], '12');
      expect(req.headers['x-rmsend-nonce'], isNotNull);
      expect(utf8.decode(req.bodyBytes), '{"confirm_name":"重要房间"}');

      // Verify against exact raw wire bytes and independently computed jsonEncode bytes
      final expectedBody = utf8.encode(jsonEncode({'confirm_name': '重要房间'}));
      expect(req.bodyBytes, expectedBody);
      final expectedCanonical = buildControlAuthMessage(
        method: 'DELETE',
        path: '/rmsend/v1/channels/ch-9',
        bodyBytes: expectedBody,
        timestampSecs: int.parse(req.headers['x-rmsend-timestamp']!),
      );
      expect(signedCanonicals.single, expectedCanonical);

      // Without confirmName bodyMap is still non-null empty map -> '{}' bytes signed
      await client.deleteChannel(creds: creds, channelId: 'ch-9');
      final req2 = requests.last;
      expect(utf8.decode(req2.bodyBytes), '{}');
      expect(signedCanonicals.last, contains('/rmsend/v1/channels/ch-9\n${crypto.sha256.convert(utf8.encode('{}'))}'));
    });

    test('approveDevice signs approval message separately from control auth message', () async {
      responder = (_) async => {'ok': true};
      await client.approveDevice(approver: creds, serverId: 'srv-1', requestId: 'req-3', code: ' 778899 ', targetPublicKeyPem: 'TARGET-PUB');
      expect(signedCanonicals, hasLength(2));
      expect(signedCanonicals[0], 'rmsend-approve-v1\nsrv-1\nreq-3\n778899\nTARGET-PUB');
      final req = requests.single;
      expect(req.path, '/rmsend/v1/device/approve');
      expect(req.headers['x-rmsend-nonce'], isNotNull);
      final body = jsonDecode(utf8.decode(req.bodyBytes)) as Map<String, dynamic>;
      expect(body['approvalSignature'], base64UrlNoPad(fakeSig));
      expect(body['role'], 'owner');
    });
  });

  group('ControlPlaneClient.probe', () {
    Future<void> withProbeServer({
      required int wellKnownStatus,
      required Object wellKnownBody,
      int healthStatus = 404,
      required Future<void> Function(String entryUrl) verify,
    }) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final entry = 'http://127.0.0.1:${server.port}';
      final sub = server.listen((r) async {
        if (r.uri.path == '/.well-known/rmsend') {
          r.response.statusCode = wellKnownStatus;
          r.response.headers.contentType = ContentType.json;
          r.response.write(wellKnownBody is String ? wellKnownBody : jsonEncode(wellKnownBody));
        } else if (r.uri.path == '/health') {
          r.response.statusCode = healthStatus;
          r.response.write('ok');
        } else {
          r.response.statusCode = 404;
        }
        await r.response.close();
      });
      try {
        await verify(entry);
      } finally {
        await sub.cancel();
        await server.close(force: true);
      }
    }

    test('200 with serverId and apiVersion returns success', () async {
      await withProbeServer(
        wellKnownStatus: 200,
        wellKnownBody: {'serverId': 'srv-probe', 'apiVersion': 1, 'claim': 'open', 'wsUrl': 'wss://x/rmsend/v1/ws'},
        verify: (entry) async {
          final r = await ControlPlaneClient.probe(entryUrl: entry);
          expect(r.ok, isTrue);
          expect(r.isLegacyServer, isFalse);
          expect(r.errorKind, isNull);
          expect(r.document, isNotNull);
          expect(r.document!.serverId, 'srv-probe');
          expect(r.document!.apiVersion, 1);
          expect(r.document!.claimOpen, isTrue);
        },
      );
    });

    test('404 well-known + 200 /health returns legacy server', () async {
      await withProbeServer(
        wellKnownStatus: 404,
        wellKnownBody: 'not found',
        healthStatus: 200,
        verify: (entry) async {
          final r = await ControlPlaneClient.probe(entryUrl: entry);
          expect(r.ok, isTrue);
          expect(r.isLegacyServer, isTrue);
          expect(r.errorKind, DiscoveryErrorKind.legacyServer);
        },
      );
    });

    test('404 well-known + 404 /health returns notRmsend failure', () async {
      await withProbeServer(
        wellKnownStatus: 404,
        wellKnownBody: 'not found',
        healthStatus: 404,
        verify: (entry) async {
          final r = await ControlPlaneClient.probe(entryUrl: entry);
          expect(r.ok, isFalse);
          expect(r.isLegacyServer, isFalse);
          expect(r.errorKind, DiscoveryErrorKind.notRmsend);
        },
      );
    });

    test('200 with invalid capability JSON returns notRmsend', () async {
      await withProbeServer(
        wellKnownStatus: 200,
        wellKnownBody: {'hello': 'world'},
        verify: (entry) async {
          final r = await ControlPlaneClient.probe(entryUrl: entry);
          expect(r.ok, isFalse);
          expect(r.errorKind, DiscoveryErrorKind.notRmsend);
        },
      );
    });

    test('unreachable port returns tcp errorKind', () async {
      // Bind and immediately close to obtain a currently unused loopback port.
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = s.port;
      await s.close(force: true);
      final r = await ControlPlaneClient.probe(entryUrl: 'http://127.0.0.1:$port', timeout: const Duration(seconds: 3));
      expect(r.ok, isFalse);
      expect(r.errorKind, DiscoveryErrorKind.tcp);
    });
  });
}
