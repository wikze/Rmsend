// Live end-to-end test: real Rust `server` binary <-> Dart `ControlPlaneClient`.
//
// Run (from repo root or app/):
//   dart run app/test/e2e/control_plane_live_test.dart
//   # or from app/:
//   dart run test/e2e/control_plane_live_test.dart
//
// Optional environment variables:
//   RMSEND_SERVER_BIN     Path to the built Rust server binary
//                         (default: <repo>/target/debug/server.exe, or `server` on non-Windows).
//   RMSEND_LIVE_PORT      TCP port on 127.0.0.1 (default: an ephemeral free port).
//   RMSEND_PYTHON         Python executable with `cryptography` installed (default: `python`).
//   RMSEND_LIVE_ENTRY_URL Connect to an externally started server instead of spawning one.
//   RMSEND_LIVE_CLAIM_CODE Claim code when RMSEND_LIVE_ENTRY_URL is used.
//   RMSEND_LIVE_KEEP_DATA_DIR  Set to `0` to delete the temp data_dir on exit (default: keep).
//
// Signing is delegated to Python `cryptography` (Ed25519 PKCS#8 PEM -> signature) through
// `ControlPlaneClient`'s injectable `signer`, so no FRB / RustLib initialization is needed.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:localsend_app/provider/control_plane/control_plane_client.dart';

const _pyHelper = r'''
import sys, json, base64, hashlib, hmac
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import (
    Encoding, PrivateFormat, PublicFormat, NoEncryption,
)

def b64url(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).decode().rstrip('=')

mode = sys.argv[1]
if mode == 'gen':
    n = int(sys.argv[2])
    out = []
    for _ in range(n):
        k = Ed25519PrivateKey.generate()
        sk = k.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()).decode()
        pk = k.public_key().public_bytes(Encoding.PEM, PublicFormat.SubjectPublicKeyInfo).decode()
        out.append({'privateKeyPem': sk, 'publicKeyPem': pk})
    print(json.dumps(out))
elif mode == 'sign':
    sk_pem = base64.b64decode(sys.argv[2]).decode()
    msg = base64.urlsafe_b64decode(sys.argv[3] + '==')
    from cryptography.hazmat.primitives.serialization import load_pem_private_key
    key = load_pem_private_key(sk_pem.encode(), password=None)
    sys.stdout.buffer.write(key.sign(msg))
elif mode == 'auth-token':
    ch, pw = sys.argv[2], sys.argv[3]
    salt = f'rmsend-channel-v1:{ch}'.encode()
    master = hashlib.pbkdf2_hmac('sha256', pw.encode(), salt, 100000, dklen=32)
    # HKDF-SHA256 extract (salt=b'rmsend-hkdf-v1') + expand(info=b'auth-token', L=32)
    prk = hmac.new(b'rmsend-hkdf-v1', master, hashlib.sha256).digest()
    okm = hmac.new(prk, b'auth-token' + b'\x01', hashlib.sha256).digest()
    print(b64url(okm))
else:
    raise SystemExit(f'unknown mode {mode}')
''';

class _ScenarioFailure implements Exception {
  final String message;
  _ScenarioFailure(this.message);
  @override
  String toString() => message;
}

Never _fail(String message) => throw _ScenarioFailure(message);

void _check(bool cond, String message) {
  if (!cond) _fail(message);
}

String _repoRoot() {
  // Walk up from current directory or script location until Cargo.toml with workspace is found.
  final candidates = <Directory>[
    Directory.current,
    File(Platform.script.toFilePath()).parent,
  ];
  for (final start in candidates) {
    var dir = start.absolute;
    for (var i = 0; i < 10; i++) {
      final cargo = File('${dir.path}${Platform.pathSeparator}Cargo.toml');
      if (cargo.existsSync() && cargo.readAsStringSync().contains('[workspace]')) {
        return dir.path;
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
  }
  return Directory.current.path;
}

Future<Map<String, dynamic>> _rawGetJson(String url) async {
  final http = HttpClient();
  try {
    final req = await http.getUrl(Uri.parse(url));
    final resp = await req.close();
    final text = await resp.transform(utf8.decoder).join();
    if (resp.statusCode != 200) {
      _fail('GET $url -> HTTP ${resp.statusCode}: $text');
    }
    return jsonDecode(text) as Map<String, dynamic>;
  } finally {
    http.close(force: true);
  }
}

Future<int> _pickFreePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

void _assertNoSensitiveKeys(Object? node, String path) {
  if (node is Map) {
    for (final entry in node.entries) {
      final key = '${entry.key}'.toLowerCase();
      if (key == 'password' || key == 'devices' || key == 'channels' || key == 'claimcode' || key == 'claim_code') {
        _fail('well-known 泄露敏感字段: $path.$key');
      }
      _assertNoSensitiveKeys(entry.value, '$path.$key');
    }
  } else if (node is List) {
    for (var i = 0; i < node.length; i++) {
      _assertNoSensitiveKeys(node[i], '$path[$i]');
    }
  }
}

Future<void> main(List<String> args) async {
  final repoRoot = _repoRoot();
  final pythonExe = Platform.environment['RMSEND_PYTHON'] ?? 'python';
  final externalEntry = Platform.environment['RMSEND_LIVE_ENTRY_URL'];
  final binaryName = Platform.isWindows ? 'server.exe' : 'server';
  final serverBin =
      Platform.environment['RMSEND_SERVER_BIN'] ??
      '$repoRoot${Platform.pathSeparator}target${Platform.pathSeparator}debug${Platform.pathSeparator}$binaryName';

  final outerTemp = await Directory.systemTemp.createTemp('rmsend-e2e-client-');
  final dataDir = await Directory.systemTemp.createTemp('rmsend-live-data-');
  final helperFile = File('${outerTemp.path}${Platform.pathSeparator}ed25519_helper.py');
  await helperFile.writeAsString(_pyHelper, encoding: utf8);

  Process? serverProc;
  final serverStdout = StringBuffer();
  final serverStderr = StringBuffer();
  final clients = <ControlPlaneClient>[];

  final results = <String, String>{};
  var passCount = 0;
  var failCount = 0;

  Future<void> runScenario(String name, Future<String> Function() body) async {
    try {
      final detail = await body();
      passCount++;
      results[name] = 'PASS';
      stdout.writeln('[PASS] $name — $detail');
    } catch (e, st) {
      failCount++;
      results[name] = 'FAIL: $e';
      stdout.writeln('[FAIL] $name — $e');
      if (e is! _ScenarioFailure) {
        stdout.writeln('$st');
      }
    }
  }

  String serverLogSnapshot() {
    final outLines = serverStdout.toString().split('\n').where((l) => l.trim().isNotEmpty).toList();
    final errLines = serverStderr.toString().split('\n').where((l) => l.trim().isNotEmpty).toList();
    final outTail = outLines.length > 25 ? outLines.sublist(outLines.length - 25) : outLines;
    final errTail = errLines.length > 25 ? errLines.sublist(errLines.length - 25) : errLines;
    return '--- server stdout (last ${outTail.length}) ---\n${outTail.join('\n')}\n'
        '--- server stderr (last ${errTail.length}) ---\n${errTail.join('\n')}';
  }

  try {
    // Check python cryptography availability up front.
    final pyCheck = await Process.run(pythonExe, ['-c', 'import cryptography; print(cryptography.__version__)']);
    if (pyCheck.exitCode != 0) {
      stderr.writeln('Python cryptography unavailable: ${pyCheck.stderr}');
      exitCode = 2;
      return;
    }

    late String entryUrl;
    late String? claimCode;

    if (externalEntry != null && externalEntry.trim().isNotEmpty) {
      entryUrl = externalEntry.trim().replaceAll(RegExp(r'/+$'), '');
      claimCode = Platform.environment['RMSEND_LIVE_CLAIM_CODE'];
      stdout.writeln('Using external server: $entryUrl');
    } else {
      if (!File(serverBin).existsSync()) {
        _fail('Server binary not found: $serverBin (run `cargo build -p server` first)');
      }
      final envPort = Platform.environment['RMSEND_LIVE_PORT'];
      final port = (envPort != null && envPort.trim().isNotEmpty) ? int.parse(envPort.trim()) : await _pickFreePort();
      entryUrl = 'http://127.0.0.1:$port';

      final env = <String, String>{
        ...Platform.environment,
        'RMSEND_DATA_DIR': dataDir.path,
        'RMSEND_CONTROL_PLANE_ENABLED': 'true',
        'SERVER_IP': '127.0.0.1',
        'SERVER_PORT': '$port',
        // Enables guest-ticket (k=tkt_...) enforcement on the WS data plane so we can test tkt_ auth.
        'SERVER_ACCESS_TOKEN': 'e2e-server-access-token-9f2c',
      };

      serverProc = await Process.start(serverBin, const [], environment: env, workingDirectory: dataDir.path);
      final pid = serverProc.pid;
      stdout.writeln('Spawned rmsend-server PID=$pid on $entryUrl, data_dir=${dataDir.path}');
      serverProc.stdout.transform(utf8.decoder).listen((chunk) {
        serverStdout.write(chunk);
      });
      serverProc.stderr.transform(utf8.decoder).listen((chunk) {
        serverStderr.write(chunk);
      });

      // Wait for readiness (poll /rmsend/health).
      final http = HttpClient()..connectionTimeout = const Duration(seconds: 2);
      var ready = false;
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (DateTime.now().isBefore(deadline)) {
        try {
          final req = await http.getUrl(Uri.parse('$entryUrl/rmsend/health')).timeout(const Duration(seconds: 2));
          final resp = await req.close();
          await resp.drain<void>();
          if (resp.statusCode == 200) {
            ready = true;
            break;
          }
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      http.close(force: true);
      if (!ready) {
        _fail('Server failed to become ready on $entryUrl within 20s.\n${serverLogSnapshot()}');
      }

      final claimFile = File('${dataDir.path}${Platform.pathSeparator}claim.code');
      if (claimFile.existsSync()) {
        claimCode = claimFile.readAsStringSync().trim();
      }
    }

    Future<List<int>> pySigner(String privateKeyPem, List<int> message) async {
      final pemB64 = base64.encode(utf8.encode(privateKeyPem));
      final msgB64 = base64Url.encode(message).replaceAll('=', '');
      final res = await Process.run(
        pythonExe,
        [helperFile.path, 'sign', pemB64, msgB64],
        stdoutEncoding: null,
      );
      if (res.exitCode != 0) {
        throw StateError('python signer failed: ${utf8.decode(res.stderr as List<int>, allowMalformed: true)}');
      }
      return res.stdout as List<int>;
    }

    final keyRes = await Process.run(pythonExe, [helperFile.path, 'gen', '3']);
    if (keyRes.exitCode != 0) {
      _fail('key generation failed: ${keyRes.stderr}');
    }
    final keys = (jsonDecode(keyRes.stdout as String) as List).cast<Map<String, dynamic>>();
    final pkA = keys[0]['publicKeyPem'] as String;
    final skA = keys[0]['privateKeyPem'] as String;
    final pkB = keys[1]['publicKeyPem'] as String;
    final skB = keys[1]['privateKeyPem'] as String;
    final pkC = keys[2]['publicKeyPem'] as String;
    final skC = keys[2]['privateKeyPem'] as String;

    String dParam(String name, String token) => base64UrlNoPad(
      utf8.encode(
        jsonEncode({
          'alias': name,
          'version': '2.0.0',
          'deviceModel': 'Windows',
          'deviceType': 'DESKTOP',
          'token': token,
        }),
      ),
    );

    final client = ControlPlaneClient(entryUrl: entryUrl, httpClient: HttpClient(), signer: pySigner);
    clients.add(client);

    late String serverId;
    late DeviceRegistrationResult regA;
    late DeviceRegistrationResult regB;
    late DeviceAuthCredentials credsA;
    late DeviceAuthCredentials credsB;
    late String ch1Id;
    late String ch1OldPassword;
    late int ch1GlobalRev;
    late int ch1Rev;
    late int ch1KeyVersion;
    late String ch2Id;
    late String ch2Name;
    String? inviteTicket;

    await runScenario('1. 服务端启动未认领 + getWellKnown 契约与敏感字段检查', () async {
      final raw = await _rawGetJson('$entryUrl/.well-known/rmsend');
      _assertNoSensitiveKeys(raw, r'$');
      final doc = await client.getWellKnown();
      _check(doc.apiVersion == 1, 'apiVersion 应为 1，实际 ${doc.apiVersion}');
      _check(doc.serverId.isNotEmpty, 'serverId 不应为空');
      _check(doc.claim == 'open', '未认领时 claim 应为 open，实际 ${doc.claim}');
      serverId = doc.serverId;
      return 'apiVersion=${doc.apiVersion}, serverId=$serverId, claim=${doc.claim}, 无 password/devices/channels 字段';
    });

    await runScenario('2. A 凭 claimCode 认领为 owner；B 注册 pending 且越权被拒', () async {
      _check(claimCode != null && RegExp(r'^\d{6}$').hasMatch(claimCode), 'claim.code 应为 6 位数字，实际: $claimCode');
      regA = await client.registerDevice(
        name: 'owner1',
        platform: 'windows',
        publicKeyPem: pkA.trim(),
        claimCode: claimCode,
      );
      _check(regA.status == 'active', 'A status 应为 active，实际 ${regA.status}');
      _check(regA.role == 'owner', 'A role 应为 owner，实际 ${regA.role}');
      _check(regA.deviceId.isNotEmpty, 'A deviceId 不应为空');
      _check(regA.serverId == serverId, 'A serverId 应与 well-known 一致');
      credsA = DeviceAuthCredentials(deviceId: regA.deviceId, privateKeyPem: skA);

      if (externalEntry == null || externalEntry.trim().isEmpty) {
        final claimFile = File('${dataDir.path}${Platform.pathSeparator}claim.code');
        _check(!claimFile.existsSync(), '认领成功后 claim.code 应被删除');
      }

      // B 不带 claimCode（服务端已认领，进入 pending 审批流程）
      regB = await client.registerDevice(name: 'PC2', platform: 'windows', publicKeyPem: pkB.trim());
      _check(regB.status == 'pending', 'B status 应为 pending，实际 ${regB.status}');
      _check(regB.deviceId.isNotEmpty, 'B deviceId 不应为空');
      _check(regB.requestId != null && regB.requestId!.isNotEmpty, 'B requestId 不应为空');
      _check(
        regB.verificationCode != null && RegExp(r'^\d{6}$').hasMatch(regB.verificationCode!),
        'B verificationCode 应为 6 位数字，实际 ${regB.verificationCode}',
      );
      credsB = DeviceAuthCredentials(deviceId: regB.deviceId, privateKeyPem: skB);

      final st = await client.getRequestStatus(creds: credsB, requestId: regB.requestId!);
      _check(st['status'] == 'pending', 'B getRequestStatus 应为 pending，实际 ${st['status']}');

      Future<void> expectRejected(Future<void> Function() action, String label, List<int> expectedStatuses) async {
        try {
          await action();
          _fail('$label 应被拒绝但成功了');
        } on ControlApiException catch (e) {
          _check(expectedStatuses.contains(e.statusCode), '$label 状态码不符合预期: 实际 ${e.statusCode}/${e.code}');
          stdout.writeln('    [$label] 拒绝结果: HTTP ${e.statusCode} code=${e.code}');
        }
      }

      await expectRejected(() => client.getSync(creds: credsB), 'B(pending) getSync', [401, 403]);
      await expectRejected(() => client.listPending(credsB), 'B(pending) listPending', [401, 403]);
      await expectRejected(
        () => client.approveDevice(
          approver: credsB,
          serverId: serverId,
          requestId: regB.requestId!,
          code: regB.verificationCode!,
          targetPublicKeyPem: pkB.trim(),
        ),
        'B(pending) 自批 approveDevice',
        [401, 403],
      );

      return 'A deviceId=${regA.deviceId}(active/owner), B deviceId=${regB.deviceId}(pending, code=${regB.verificationCode})';
    });

    await runScenario('3. A approveDevice 错码 code_mismatch -> 正确批准 -> B active 同步', () async {
      final realCode = regB.verificationCode!;
      final wrongCode = realCode == '000000' ? '999999' : '000000';
      try {
        await client.approveDevice(
          approver: credsA,
          serverId: serverId,
          requestId: regB.requestId!,
          code: wrongCode,
          targetPublicKeyPem: pkB.trim(),
        );
        _fail('错误验证码批准竟然成功');
      } on ControlApiException catch (e) {
        _check(e.statusCode == 403 && e.code == 'code_mismatch', '错码应 403 code_mismatch，实际 ${e.statusCode} ${e.code}');
        stdout.writeln('    [approve 错码] HTTP ${e.statusCode} code=${e.code}');
      }

      final approved = await client.approveDevice(
        approver: credsA,
        serverId: serverId,
        requestId: regB.requestId!,
        code: realCode,
        targetPublicKeyPem: pkB.trim(),
      );
      _check(approved['status'] == 'approved', 'approveDevice 返回 status 应为 approved，实际 ${approved['status']}');

      final st = await client.getRequestStatus(creds: credsB, requestId: regB.requestId!);
      _check(st['status'] == 'approved', 'B 轮询 getRequestStatus 应为 approved，实际 ${st['status']}');

      final sync = await client.getSync(creds: credsB, since: 0);
      _check(sync.serverId == serverId, 'B getSync serverId 应匹配');
      return '错码 403 code_mismatch -> 批准 approved -> B getSync(200) 成功, revision=${sync.revision}';
    });

    await runScenario('4. 建两个频道 + If-Match CAS 更新与旧 revision 409 冲突', () async {
      final c1 = await client.createChannel(creds: credsA, name: '测试A');
      ch1Id = c1.channel.channelId;
      ch1OldPassword = c1.channel.password;
      ch1GlobalRev = c1.revision;
      ch1Rev = c1.channel.revision;
      ch1KeyVersion = c1.channel.keyVersion;
      _check(c1.channel.name == '测试A', '频道1名称不正确: ${c1.channel.name}');
      _check(ch1OldPassword.isNotEmpty, '频道1密码不应为空');

      final c2 = await client.createChannel(creds: credsA, name: 'b频道');
      ch2Id = c2.channel.channelId;
      ch2Name = c2.channel.name;
      _check(ch2Name == 'b频道' && c2.channel.password.isNotEmpty, '频道2创建结果异常');

      final syncB = await client.getSync(creds: credsB, since: 0);
      final names = syncB.channels.map((c) => c.name).toSet();
      _check(names.contains('测试A') && names.contains('b频道'), 'B getSync 未看到两个频道: $names');
      _check(syncB.channels.every((c) => c.password.isNotEmpty), 'B getSync 存在空密码频道');

      final upd = await client.updateChannel(
        creds: credsA,
        channelId: ch1Id,
        ifMatch: ch1Rev,
        name: '测试A-已改名',
      );
      _check(upd.changed == true, 'updateChannel 应 changed=true');
      _check(upd.channel.name == '测试A-已改名', '改名未生效: ${upd.channel.name}');
      _check(upd.channel.revision > ch1Rev && upd.revision > ch1GlobalRev, 'revision 未递增: ${upd.revision}');
      stdout.writeln('    [CAS] channel.revision $ch1Rev -> ${upd.channel.revision} (全局 config revision $ch1GlobalRev -> ${upd.revision})');

      try {
        await client.updateChannel(
          creds: credsB,
          channelId: ch1Id,
          ifMatch: ch1Rev, // 旧 revision
          name: 'B旧版本覆盖',
        );
        _fail('B 用旧 revision 更新竟然成功（CAS 未生效）');
      } on ControlApiException catch (e) {
        _check(e.statusCode == 409, 'CAS 冲突应 409，实际 ${e.statusCode} ${e.code}');
        _check(
          e.currentRevision != null && e.currentRevision == upd.channel.revision,
          'currentRevision 不符: ${e.currentRevision} vs ${upd.channel.revision}',
        );
        _check(e.conflictChannel != null, 'conflictChannel 不应为空');
        _check(e.conflictChannel!['name'] == '测试A-已改名', 'conflictChannel.name 不符: ${e.conflictChannel}');
        stdout.writeln('    [CAS 409] code=${e.code}, currentRevision=${e.currentRevision}, conflictChannel.name=${e.conflictChannel!['name']}');
      }

      ch1Rev = upd.channel.revision;
      ch1GlobalRev = upd.revision;
      ch1KeyVersion = upd.channel.keyVersion;
      return 'B 可见 2 频道且密码非空；A 改名 revision 2->4；B 旧 rev(2) 触发 409 conflict + currentRevision=4 + conflictChannel';
    });

    await runScenario('5. rotate:true 轮换密码 keyVersion+1，B 增量同步拿到新密码', () async {
      final before = await client.getSync(creds: credsB, since: 0);
      final sinceRev = before.revision;
      final rot = await client.updateChannel(
        creds: credsA,
        channelId: ch1Id,
        ifMatch: ch1Rev,
        rotate: true,
      );
      _check(rot.channel.keyVersion == ch1KeyVersion + 1, 'keyVersion 应 +1: 期望 ${ch1KeyVersion + 1}, 实际 ${rot.channel.keyVersion}');
      _check(rot.channel.password.isNotEmpty && rot.channel.password != ch1OldPassword, '轮换后密码应非空且与旧密码不同');

      final inc = await client.getSync(creds: credsB, since: sinceRev);
      final match = inc.events
          .where(
            (e) => e.channelId == ch1Id && e.payload['password'] == rot.channel.password,
          )
          .toList();
      _check(match.isNotEmpty, 'B 增量事件未拿到新密码，事件数=${inc.events.length}, ops=${inc.events.map((e) => e.op).toList()}');

      ch1OldPassword = rot.channel.password;
      ch1Rev = rot.channel.revision;
      ch1KeyVersion = rot.channel.keyVersion;
      return 'keyVersion=$ch1KeyVersion, 新密码非空且不同；B getSync(since:$sinceRev) 在 ${inc.events.length} 个事件中拿到新密码';
    });

    await runScenario('6. createInvite 票据 + WS tkt_ 票据 / owner 签名连接', () async {
      final inv = await client.createInvite(creds: credsA, channelId: ch1Id, expiresInSecs: 600);
      _check(inv.ticket.startsWith('tkt_'), 'ticket 应以 tkt_ 开头: ${inv.ticket}');
      _check(inv.inviteId > 0, 'inviteId 应 > 0');
      inviteTicket = inv.ticket;

      // 可选附加验证：计算派生 channel auth_token 并用 Dart WebSocket.connect 实测 WS 升级。
      final authTokenRes = await Process.run(pythonExe, [helperFile.path, 'auth-token', ch1Id, ch1OldPassword]);
      _check(authTokenRes.exitCode == 0, '计算 channel auth_token 失败: ${authTokenRes.stderr}');
      final authToken = (authTokenRes.stdout as String).trim();

      final wsBase = entryUrl.replaceFirst('http://', 'ws://');

      // 6a: 合法 tkt_ + 正确 channel auth_token -> 升级成功
      final guestUri = Uri.parse(
        '$wsBase/rmsend/v1/ws?c=$ch1Id&a=${Uri.encodeQueryComponent(authToken)}&k=${Uri.encodeQueryComponent(inv.ticket)}&d=${Uri.encodeQueryComponent(dParam('guest-e2e', 'guest-token-001'))}',
      );
      final guestWs = await WebSocket.connect(guestUri.toString()).timeout(const Duration(seconds: 5));
      await guestWs.close();
      stdout.writeln('    [WS guest] 合法 tkt_ 票据 + 频道密码派生 token 握手成功');

      // 6b: 伪造 tkt_ -> 403 拒绝（仅本脚本自建带 SERVER_ACCESS_TOKEN 的服务端可确定性断言）
      if (externalEntry == null || externalEntry.trim().isEmpty) {
        var rejected = false;
        try {
          final badWs = await WebSocket.connect(
            '$wsBase/rmsend/v1/ws?c=$ch1Id&a=${Uri.encodeQueryComponent(authToken)}&k=tkt_forged_invalid&d=${Uri.encodeQueryComponent(dParam('bad-guest', 'guest-token-bad'))}',
          ).timeout(const Duration(seconds: 5));
          await badWs.close();
        } on WebSocketException catch (e) {
          rejected = e.message.contains('403') || e.toString().contains('403');
        }
        _check(rejected, '伪造 tkt_ 应被 WS 以 403 拒绝');
        stdout.writeln('    [WS guest] 伪造 tkt_ 被 403 拒绝');
      }

      // 6c: Owner 签名 WS 连接（X-Rmsend-* 签名头 + 频道 auth_token，不带 k）
      final ownerHeaders = await client.buildSignedHeaders(
        creds: credsA,
        method: 'GET',
        path: '/rmsend/v1/ws',
        body: const [],
        includeNonce: false,
      );
      final ownerWs = await WebSocket.connect(
        '$wsBase/rmsend/v1/ws?c=$ch1Id&a=${Uri.encodeQueryComponent(authToken)}&d=${Uri.encodeQueryComponent(dParam('owner-e2e', 'owner-token-001'))}',
        headers: ownerHeaders,
      ).timeout(const Duration(seconds: 5));
      await ownerWs.close();
      stdout.writeln('    [WS owner] X-Rmsend-* 签名连接成功');

      return 'ticket=${inv.ticket.substring(0, 12)}... (inviteId=${inv.inviteId}), WS: 合法 tkt_ 通过 / 伪造 tkt_ 403 / owner 签名通过';
    });

    await runScenario('7. A revokeDevice 撤销 B -> B getSync 403 device_revoked；A 撤自己 409 last_owner', () async {
      await client.revokeDevice(creds: credsA, deviceId: regB.deviceId);
      try {
        await client.getSync(creds: credsB);
        _fail('B 被撤销后 getSync 竟然成功');
      } on ControlApiException catch (e) {
        _check(e.statusCode == 403, '被撤销后应 403，实际 ${e.statusCode} ${e.code}');
        _check(e.isDeviceRevoked, 'isDeviceRevoked 应为 true，实际 code=${e.code}');
        _check(e.code == 'device_revoked', 'code 应为 device_revoked，实际 ${e.code}');
        stdout.writeln('    [revoke B] B getSync -> HTTP ${e.statusCode} code=${e.code} isDeviceRevoked=${e.isDeviceRevoked}');
      }

      // 附加：被撤销 owner 的 WS 签名连接也应被拒（403）
      final wsBase = entryUrl.replaceFirst('http://', 'ws://');
      final revokedHeaders = await client.buildSignedHeaders(
        creds: credsB,
        method: 'GET',
        path: '/rmsend/v1/ws',
        body: const [],
        includeNonce: false,
      );
      final authTokenRes2 = await Process.run(pythonExe, [helperFile.path, 'auth-token', ch1Id, ch1OldPassword]);
      final authToken2 = (authTokenRes2.stdout as String).trim();
      final revokedWsUri =
          '$wsBase/rmsend/v1/ws?c=$ch1Id&a=${Uri.encodeQueryComponent(authToken2)}&d=${Uri.encodeQueryComponent(dParam('revoked-owner-e2e', 'owner-token-revoked'))}';
      try {
        final ws = await WebSocket.connect(revokedWsUri, headers: revokedHeaders).timeout(const Duration(seconds: 5));
        await ws.close();
        _fail('被撤销 B 的 WS 签名连接竟然成功');
      } on WebSocketException catch (e) {
        _check(e.toString().contains('403'), '被撤销 B 的 WS 应 403，实际 $e');
        stdout.writeln('    [revoke B] B 签名 WS 连接被 403 拒绝');
      }

      try {
        await client.revokeDevice(creds: credsA, deviceId: regA.deviceId);
        _fail('撤销唯一 owner 竟然成功');
      } on ControlApiException catch (e) {
        _check(e.statusCode == 409 && e.code == 'last_owner', '撤自己应 409 last_owner，实际 ${e.statusCode} ${e.code}');
        stdout.writeln('    [revoke self] HTTP ${e.statusCode} code=${e.code}');
      }
      return '撤销 B 成功且 B getSync 403 device_revoked(isDeviceRevoked=true)、WS 403；A 撤自己 409 last_owner';
    });

    await runScenario('8. deleteChannel 删除 + tombstone + 同 ID 重建 409 tombstoned', () async {
      // 错 confirmName 先验证一次拒绝保护
      try {
        await client.deleteChannel(creds: credsA, channelId: ch2Id, confirmName: '错误确认名');
        _fail('错误 confirmName 竟然删除成功');
      } on ControlApiException catch (e) {
        _check(e.statusCode == 400, '错 confirmName 应 400，实际 ${e.statusCode} ${e.code}');
      }

      await client.deleteChannel(creds: credsA, channelId: ch2Id, confirmName: ch2Name);
      final sync = await client.getSync(creds: credsA, since: 0);
      _check(!sync.channels.any((c) => c.channelId == ch2Id), '全量 channels 仍包含已删除频道');
      _check(sync.tombstoneChannelIds.contains(ch2Id), 'tombstoneChannelIds 未包含已删除频道: ${sync.tombstoneChannelIds}');

      try {
        await client.createChannel(creds: credsA, channelId: ch2Id, name: '同名ID重建');
        _fail('tombstone 频道 ID 重建竟然成功');
      } on ControlApiException catch (e) {
        _check(e.statusCode == 409, 'tombstone 重建应 409，实际 ${e.statusCode} ${e.code}');
        _check(e.code == 'channel_tombstoned', '错误码应为 channel_tombstoned，实际 ${e.code}');
        stdout.writeln('    [tombstone] 重建同 ID -> HTTP ${e.statusCode} code=${e.code}');
      }
      return '错 confirmName 400；删除后 channels 不含它且 tombstoneChannelIds 含它；同 ID 重建 409 channel_tombstoned';
    });

    // Suppress unused local key warnings while keeping key C available for ad-hoc extension.
    assert(pkC.length + skC.length > 0);
    assert(inviteTicket != null);

    stdout.writeln('\n================ SUMMARY ================');
    results.forEach((k, v) => stdout.writeln('  $v | $k'));
    stdout.writeln('Total: ${results.length}, PASS: $passCount, FAIL: $failCount');
  } catch (e, st) {
    stdout.writeln('FATAL harness error: $e\n$st');
    stdout.writeln(serverLogSnapshot());
    exitCode = 2;
  } finally {
    for (final c in clients) {
      c.close(force: true);
    }
    if (serverProc != null) {
      final pid = serverProc.pid;
      // Kill ONLY the exact child PID spawned by this script (never taskkill by name).
      serverProc.kill(ProcessSignal.sigkill);
      try {
        await serverProc.exitCode.timeout(const Duration(seconds: 5));
      } catch (_) {}
      stdout.writeln('Stopped spawned rmsend-server PID=$pid');
    }
    // Persist server logs inside data_dir for post-mortem inspection.
    try {
      if (dataDir.existsSync()) {
        await File('${dataDir.path}${Platform.pathSeparator}server-stdout.log').writeAsString(serverStdout.toString());
        await File('${dataDir.path}${Platform.pathSeparator}server-stderr.log').writeAsString(serverStderr.toString());
      }
    } catch (_) {}

    // Clean temporary helper junk outside data_dir; keep data_dir unless opted out.
    try {
      if (outerTemp.existsSync()) await outerTemp.delete(recursive: true);
    } catch (e) {
      stdout.writeln('Warning: failed to clean outerTemp: $e');
    }
    if (dataDir.existsSync()) {
      if (Platform.environment['RMSEND_LIVE_KEEP_DATA_DIR'] == '0') {
        try {
          await dataDir.delete(recursive: true);
        } catch (_) {}
      } else {
        stdout.writeln('Preserved data_dir: ${dataDir.path}');
      }
    }
  }

  exitCode = failCount == 0 ? 0 : 1;
}
