import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:bowel/app/diagnostics.dart';
import 'package:bowel/app/i18n.dart';

void main() {
  setUp(() => language = 'zh');

  final at = DateTime.parse('2026-12-09T11:56:07.489471Z');
  const node = '🇸🇬 【亚洲】新加坡01丨Vless\u200b‹58e499';
  const session = '1796817325029_557910';
  const raw = '''2026-12-09T11:56:05.143Z self check ->
context=ok isRunning=true desired=true session=$session
vpn-status={"status":"running","sessionId":"$session","updatedAt":1796817360476,"error":"","tunFd":32,"vpnId":"$session"}
view={"language":"zh","vpn":"on","node":"$node","providerName":"Private Provider","issue":{"text":"$node unavailable"}}
control=tcp
logs=[]
''';
  const report = <String, dynamic>{
    'status': 'running', 'state': 'on', 'bgTask': 'running', 'auth': 'unknown',
    'dataPlane': '2026-12-09T11:56:04Z stage=ready tunFd=32',
    'extExit': '2026-12-09T11:50:00Z exit=onDestroy', 'control': 'tcp', 'isRunning': true,
    'core': 'mihomo 1.10.0', 'nodes': 20, 'providers': 1, 'routes': 6,
    'rules': 159, 'exit': node, 'logs': 0, 'viewError': '', 'lastLost': '',
  };

  test('summary distinguishes connection, recovery and unavailable states', () {
    expect(diagnosticConnectionState({'state': 'on'}), '已连接');
    expect(diagnosticConnectionState({'state': 'verifying'}), '连接中');
    expect(diagnosticConnectionState({'state': 'target_missing', 'control': 'on', 'recovering': true}), '未设置探测地址');
    expect(diagnosticConnectionState({'state': 'degraded', 'recovering': true}), '重连中');
    expect(diagnosticConnectionState({'state': 'off'}), '未连接');
    expect(diagnosticConnectionState({'state': 'off', 'recovering': true}), '正在恢复连接');
    expect(diagnosticConnectionState({'state': 'starting'}), '正在连接');
    expect(diagnosticConnectionState({'state': 'stopping'}), '正在断开');
    expect(diagnosticConnectionState({}), '状态未知');
    expect(diagnosticBackgroundState({'bgTask': 'running'}), '运行中');
    expect(diagnosticBackgroundState({'bgTask': 'off'}), '未运行');
    expect(diagnosticBackgroundState({'bgTask': 'suspended'}), '已暂停');
    expect(diagnosticBackgroundState({}), '状态未知');
  });

  test('historical crashes use readable names and the actual exit timestamp', () {
    final exit = diagnosticLastExit({'entryLaunch': jsonEncode({
      'at': '2026-12-11T17:22:27.380Z', 'lastExitReason': 3,
      'lastExitDetailInfo': {'timestamp': 1797009740654},
    })});
    expect(exit.value, '应用崩溃');
    expect(exit.at?.millisecondsSinceEpoch, 1797009740654);
    expect(diagnosticLastExit({'entryLaunch': '{broken'}).value, '没有退出记录');
    expect(diagnosticLastExit({}).at, isNull);
    expect(diagnosticLastExit({'entryLaunch': '{"lastExitReason":0}'}).value, '状态未知');
    expect(diagnosticLastExit({'entryLaunch': '{"lastExitReason":5}'}).value, '应用无响应');
    expect(diagnosticLastExit({'entryLaunch': '{"lastExitReason":8}'}).value, '应用更新');
  });

  test('summary labels follow all four interface languages', () {
    for (final (lang, connected, targetMissing, crash) in [
      ('zh', '已连接', '未设置探测地址', '应用崩溃'),
      ('zh-Hant', '已連線', '未設定探測位址', '應用程式當機'),
      ('en', 'Connected', 'Probe URL not set', 'App crashed'),
      ('ja', '接続済み', '確認先が未設定', 'アプリがクラッシュしました'),
    ]) {
      language = lang;
      expect(diagnosticConnectionState({'state': 'on'}), connected, reason: lang);
      expect(diagnosticConnectionState({'state': 'target_missing', 'control': 'on'}), targetMissing, reason: lang);
      expect(diagnosticLastExit({'entryLaunch': '{"lastExitReason":3}'}).value, crash, reason: lang);
    }
  });

  test('full export preserves the complete raw log and report', () {
    final text = diagnosticText(report, raw, at: at, redact: false);
    expect(text, startsWith('Bowel diagnostics 2026-12-09T19:56:07.489471+08:00 (UTC+8)\n'));
    expect(text, contains('dataPlaneBeijing=2026-12-09T19:56:04.000+08:00 stage=ready tunFd=32'));
    expect(text, contains('2026-12-09T11:56:05.143Z self check ->'));
    expect(text, contains('vpn.state=on\nisRunning=true\ncontrol=tcp\nbgTask=running\nauth=unknown'));
    expect(text, contains('dataPlane=2026-12-09T11:56:04Z stage=ready tunFd=32'));
    expect(text, contains('exit=$node'));
    expect(text, endsWith('--- log ---\n$raw'));
    expect(text.split(raw).length - 1, 1, reason: 'complete app log is included once');
    expect(text, isNot(contains('<redacted>')));
  });

  test('redacted export keeps the timeline and diagnostic counters', () {
    final text = diagnosticText(report, raw, at: at, redact: true, names: [node]);
    for (final secret in [session, node, 'Private Provider', 'tunFd":32']) {
      expect(text, isNot(contains(secret)), reason: secret);
    }
    for (final useful in [
      'vpn.status=running', 'vpn.state=on', 'stage=ready', 'bgTask=running',
      'control=tcp', 'core=mihomo 1.10.0',
      'nodes=20 providers=1 routes=6 rules=159', 'logs=0',
      '2026-12-09T11:56:05.143Z self check ->', 'logs=[]',
    ]) {
      expect(text, contains(useful), reason: useful);
    }
    expect(text, contains('session=<redacted>'));
    expect(text, contains('tunFd=<redacted>'));
  });

  test('full export keeps core errors beyond the old 400 character limit', () {
    const error = '[TCP] dial DIRECT destination.example.com:443 error: network is unreachable';
    final coreLogs = jsonEncode([
      {'time': 1796817360000, 'level': 'info', 'text': List.filled(600, 'x').join()},
      {'time': 1796817359000, 'level': 'warning', 'text': error},
    ]);
    final text = diagnosticText({...report, 'coreLogs': coreLogs}, raw, at: at, redact: false);
    expect(text, contains('--- core logs ---\n$coreLogs\n'));
    expect(text, contains(error));
    expect(text.split(coreLogs).length - 1, 1, reason: 'complete core log is included once');
    expect(text, endsWith('--- log ---\n$raw'));
  });

  test('core error export redacts addresses and credentials but keeps the reason', () {
    final coreLogs = jsonEncode([
      {'time': 1796817360000, 'level': 'warning',
        'text': '[TCP] dial DIRECT $node destination.example.com:443 (203.0.113.9:443) error: network is unreachable'},
      {'token': 'core-log-secret', 'sessionId': session},
    ]);
    final text = diagnosticText({...report, 'coreLogs': coreLogs}, raw,
      at: at, redact: true, names: [node]);
    for (final secret in [node, session, 'destination.example.com', '203.0.113.9', 'core-log-secret']) {
      expect(text, isNot(contains(secret)), reason: secret);
    }
    expect(text, contains('--- core logs ---'));
    expect(text, contains('network is unreachable'));
    expect(text, contains('warning'));
    expect(text, contains('1796817360000'));
  });

  test('launch reasons remain readable and are redacted with the rest of the export', () {
    final launch = jsonEncode({
      'lastExitReason': 5,
      'lastExitMessage': 'APP_FREEZE while opening private.example.com',
      'lastExitDetailInfo': {'timestamp': 1797008052000, 'exitSubReason': 1, 'token': 'launch-secret'},
    });
    final full = diagnosticText({...report, 'entryLaunch': launch}, raw, at: at, redact: false);
    expect(full, contains('entryLaunch=$launch'));
    final redacted = diagnosticText({...report, 'entryLaunch': launch}, raw, at: at, redact: true);
    expect(redacted, contains('"lastExitReason":5'));
    expect(redacted, contains('APP_FREEZE'));
    expect(redacted, contains('1797008052000'));
    expect(redacted, isNot(contains('private.example.com')));
    expect(redacted, isNot(contains('launch-secret')));
  });

  test('redacts credentials, subscription links, IPv4 and IPv6', () {
    const input = '''https://user:pass@subscription.example.org/api?token=abc123&key=def456
vless://another-secret@proxy.example.org:443#node
{"token":"json-secret","password":"p@ssword","uuid":"user-uuid","auth":"auth-secret"}
Authorization: Bearer bearer-secret
password=plain-secret refresh_token=refresh-secret
[TCP] 172.19.0.1:36182 --> destination.example.com:443 using DIRECT
ipv6=2001:db8::beef address=[fe80::1%wlan0] ::1
2026-12-09T11:56:05.143Z core not answering; rechecking before a rebuild
''';
    final out = redactDiagnostics(input);
    for (final secret in [
      'user:pass', 'subscription.example.org', 'abc123', 'def456',
      'another-secret', 'proxy.example.org', 'json-secret', 'p@ssword',
      'user-uuid', 'auth-secret', 'bearer-secret', 'plain-secret', 'refresh-secret',
      '172.19.0.1', 'destination.example.com', '2001:db8::beef', 'fe80::1', '::1',
    ]) {
      expect(out, isNot(contains(secret)), reason: secret);
    }
    expect(out, contains('2026-12-09T11:56:05.143Z'));
    expect(out, contains('core not answering; rechecking before a rebuild'));
    expect(out, contains('using DIRECT'));
  });

  test('names matching credential keys cannot bypass redaction', () {
    final out = redactDiagnostics('{"token":"credential123","password":"credential456","secret":"credential789"}',
      names: ['token', 'password', 'secret']);
    expect(out, isNot(contains('credential123')));
    expect(out, isNot(contains('credential456')));
    expect(out, isNot(contains('credential789')));
  });

  test('fault exports retain raw metadata and complete stacks while redacting secrets', () {
    const buildId = 'a1b2c3d4-1122-3344-5566-778899aabbcc';
    const uuid = '01234567-89ab-cdef-0123-456789abcdef';
    const sourceHash = 'aa12bb34cc56dd78ee90ff12aa34bb56cc78dd90';
    final stack = '''Reason: SIGSEGV
#00 pc 0x000000001234abcd /data/storage/el1/bundle/libs/arm64/libapp.so (CrashFunction+16) (BuildId: $buildId)
#01 pc 000000000000beef /system/lib64/libflutter.so (flutter::Shell::Run+32)
#02 pc 0x00000000deadbeef /data/storage/el1/bundle/libs/arm64/libentry.so (BowelStart+8)
#03 pc 0x00000000cafebabe /data/storage/el1/bundle/libs/arm64/libbowel.so (main.BowelCall+24)
#04 EntryAbility.onCreate (/home/FakeUser/project/EntryAbility.ets:71:9)
#05 _DiagnosticDetailsState._load (/Users/FakeUser/project/diag.dart:249:7)
#06 modules.abc /data/storage/el1/bundle/ets/modules.abc
${List.filled(14000, 'x').join()}
#99 pc 0x00000000faceb00c /data/storage/el1/bundle/libs/arm64/libapp.so (CompleteTailFunction+64)
node=$node token=fault-secret https://fakeuser:fakepass@private.example.com/subscription?token=url-secret
$uuid
''';
    final faults = jsonEncode({
      'state': 'watching', 'error': '', 'limits': {'events': 8, 'logBytes': 262144},
      'dropped': 2, 'clearedAt': 1797009000000, 'futureMetadata': {'revision': 7},
      'events': [{
        'id': 'fault-1', 'event': 'APP_CRASH', 'domain': 'OS', 'eventType': 1,
        'receivedAt': '2026-12-12T09:20:07Z',
        'params': {'token': 'params-secret', 'uuid': uuid, 'node': node, 'source': '/home/FakeUser/src/EntryAbility.ets:71'},
        'logs': [
          {'path': '/data/storage/el2/base/cache/FakeSandbox/cppcrash.log', 'status': 'collected', 'text': stack, 'bytes': utf8.encode(stack).length, 'truncated': false},
          {'path': '/data/storage/el2/base/cache/FakeSandbox/missing.log', 'status': 'missing', 'text': '', 'bytes': 0, 'truncated': false},
          {'path': '/data/storage/el2/base/cache/FakeSandbox/error.log', 'status': 'error', 'text': '', 'bytes': 0, 'truncated': false, 'error': 'permission denied'},
          {'path': '/data/storage/el2/base/cache/FakeSandbox/large.log', 'status': 'truncated', 'text': 'collected prefix', 'bytes': 16, 'truncated': true},
        ],
      }],
    });
    final build = jsonEncode({'source': sourceHash, 'buildId': buildId, 'limits': {'logBytes': 262144}});
    final pending = [{'method': 'logs', 'elapsedMs': 3210}];
    final input = {...report, 'systemFaults': faults, 'diagnosticBuild': build, 'pendingCoreJobs': pending,
      'vpnEvents': '2026-12-12T09:20:00Z stopTunnel begin session=$session'};
    final full = diagnosticText(input, raw, at: at, redact: false);
    expect(full, contains('systemFaults=$faults\n'));
    expect(full.split(faults).length - 1, 1, reason: 'complete crash record is included once');
    expect(full.split(raw).length - 1, 1, reason: 'complete app log is included once');
    expect(full, contains('diagnosticBuild=$build\n'));
    expect(full, contains('pendingCoreJobs=${jsonEncode(pending)}\n'));
    expect(full, contains('--- vpn lifecycle ---\n${input['vpnEvents']}\n'));
    expect(full, contains('CompleteTailFunction+64'));
    expect(full, contains('fault-secret'));
    final redacted = diagnosticText(input, raw, at: at, redact: true, names: [node]);
    for (final secret in ['FakeUser', 'FakeSandbox', 'fault-secret', 'params-secret', 'private.example.com', 'fakepass', 'url-secret', uuid, session, node]) {
      expect(redacted, isNot(contains(secret)), reason: secret);
    }
    for (final marker in ['0x000000001234abcd', 'CrashFunction+16', buildId, sourceHash,
      'libapp.so', 'libflutter.so', 'libentry.so', 'libbowel.so', 'main.BowelCall', 'EntryAbility.onCreate',
      '"source":"<path>/EntryAbility.ets:71"', 'EntryAbility.ets:71', 'diag.dart:249:7', 'modules.abc', 'CompleteTailFunction+64',
      '"status":"missing"', '"status":"error"', '"status":"truncated"', '"truncated":true',
      '"futureMetadata":{"revision":7}', '"dropped":2', '1797009000000', '"domain":"OS"',
      '"logBytes":262144', '"elapsedMs":3210', 'stopTunnel begin']) {
      expect(redacted, contains(marker), reason: marker);
    }
    final exportedFaults = redacted.split('\n').firstWhere((line) => line.startsWith('systemFaults=')).substring('systemFaults='.length);
    expect(jsonDecode(exportedFaults)['events'][0]['logs'], hasLength(4));
  });

  test('fault file failures differ from watcher unavailable and old reports remain compatible', () {
    final missing = jsonEncode({'state': 'watching', 'error': '', 'events': [
      {'id': 'fault-2', 'event': 'APP_FREEZE', 'params': {}, 'logs': [
        {'path': '/data/storage/el2/base/missing.log', 'status': 'missing', 'text': '', 'bytes': 0, 'truncated': false},
      ]},
    ]});
    final unavailable = jsonEncode({'state': 'unavailable', 'error': 'watcher unsupported', 'events': []});
    final error = jsonEncode({'state': 'error', 'error': 'watcher registration failed', 'events': []});
    expect(diagnosticDetails({'systemFaults': missing}, '').faults, contains('"status":"missing"'));
    expect(diagnosticDetails({'systemFaults': missing}, '').faults, contains('"state":"watching"'));
    expect(diagnosticDetails({'systemFaults': unavailable}, '').faults, contains('watcher unsupported'));
    expect(diagnosticDetails({'systemFaults': error}, '').faults, contains('watcher registration failed'));
    expect(diagnosticDetails({'systemFaults': '{broken token=partial-secret'}, '').faults, isNot(contains('partial-secret')));
    final empty = diagnosticDetails({'systemFaults': '{"state":"watching","error":"","events":[]}', 'diagnosticBuild': '{"source":"aa12bb34"}'}, '');
    expect(empty.logs, isEmpty);
    expect(empty.faults, isEmpty);
    expect(empty.build, contains('aa12bb34'));
    final old = diagnosticText(report, raw, at: at, redact: false);
    expect(old, isNot(contains('systemFaults=')));
    expect(old, isNot(contains('diagnosticBuild=')));
    expect(old, isNot(contains('pendingCoreJobs=')));
    expect(old, isNot(contains('--- vpn lifecycle ---')));
    expect(diagnosticDetails(report, raw).faults, isEmpty);
  });

  test('code basenames are retained only as source locations or stack libraries', () {
    final out = redactDiagnostics(r'''token=tail-secret
api.so user.dart proxy.ets private.abc libprivate.so attacker.libapp.so
https://libapp.so/sub?token=url-secret
#00 pc 0x1234 libapp.so (CrashFunction+16)
#01 pc 0xbeef main.BowelCall(GoFunction+8)
at run (C:\Users\FakeUser\project\main.dart:42:3)
{"path":"C:\\Users\\FakeUser\\project\\EntryAbility.ets:12:4"}
{"source":"/home/FakeUser/project/modules.abc"}
''');
    for (final secret in ['tail-secret', 'api.so', 'user.dart', 'proxy.ets', 'private.abc', 'libprivate.so', 'attacker.libapp.so', 'url-secret', 'FakeUser']) {
      expect(out, isNot(contains(secret)), reason: secret);
    }
    for (final marker in ['0x1234', 'libapp.so', 'CrashFunction+16', 'main.BowelCall', 'main.dart:42:3', 'EntryAbility.ets:12:4', 'modules.abc']) {
      expect(out, contains(marker), reason: marker);
    }
  });

  test('structured code fields survive redaction and personal paths with spaces do not', () {
    final faults = jsonEncode({'state': 'watching', 'events': [{'event': 'APP_CRASH',
      'params': {'file': 'main.dart', 'library': 'libentry.so', 'module': 'modules.abc',
        'source': '/home/Fake User/private project/EntryAbility.ets:71'},
      'logs': [{'status': 'collected', 'text': r'''#00 pc 0x1234 /Users/Fake User/private project/libentry.so (BowelCall+8)
#01 at Main.run (C:\Users\Another User\private project\main.dart:42:3)
{"path":"C:\\Users\\Another User\\private project\\main.dart:42:3"}
/home/Fake User/private project/secret.log
'''}]}]});
    final out = diagnosticText({...report, 'systemFaults': faults}, '', at: at, redact: true);
    for (final value in ['Fake User', 'Another User', 'private project', 'secret.log']) {
      expect(out, isNot(contains(value)), reason: value);
    }
    for (final value in ['"file":"main.dart"', '"library":"libentry.so"', '"module":"modules.abc"',
      '"source":"<path>/EntryAbility.ets:71"', 'libentry.so', 'main.dart:42:3', '0x1234']) {
      expect(out, contains(value), reason: value);
    }
  });

  test('Beijing timeline covers structured times and keeps original evidence', () {
    const stack = '2026-12-11T17:22:20Z external stack timestamp\n'
      '#00 pc 0x1234 libapp.so (BuildId: abcdef123456)';
    final build = jsonEncode({'buildId': 'fix14-20261211T172220Z-abcdef12',
      'builtAt': '2026-12-11T17:22:20Z'});
    final launch = jsonEncode({'at': '2026-12-11T17:22:20.654',
      'lastExitDetailInfo': {'timestamp': 1797009740654}});
    final faults = jsonEncode({'state': 'watching', 'events': [{
      'receivedAt': '2026-12-12T01:22:21+08:00',
      'params': {'time': 1797009740654}, 'logs': [{'text': stack}],
    }]});
    final input = <String, dynamic>{...report, 'entryLaunch': launch,
      'diagnosticBuild': build, 'systemFaults': faults,
      'coreLogs': '[{"time":1797009740654,"text":"test"}]',
      'vpnEvents': '2026-12-11T17:22:20Z stopTunnel begin'};
    const appLog = '2026-12-11T17:22:20Z ability launch: {"at":"2026-12-11T17:22:20Z"}\n';
    final full = diagnosticText(input, appLog, at: at, redact: false);
    for (final marker in ['"atBeijing":"2026-12-12T01:22:20.654+08:00"',
      '"timestamp":1797009740654', '"timestampBeijing":"2026-12-12T01:22:20.654+08:00"',
      '2026-12-11T17:22:20Z stopTunnel begin',
      'entryLaunchBeijing={"at":"2026-12-11T17:22:20.654","atBeijing":"2026-12-12T01:22:20.654+08:00","lastExitDetailInfo":{"timestamp":1797009740654,"timestampBeijing":"2026-12-12T01:22:20.654+08:00"}}',
      'entryLaunch=$launch', 'systemFaults=$faults', 'diagnosticBuild=$build']) {
      expect(full, contains(marker), reason: marker);
    }
    expect(full, isNot(contains('systemFaultsBeijing=')));
    expect(full, isNot(contains('coreLogsBeijing=')));
    expect(full, endsWith('--- log ---\n$appLog'));
    final details = diagnosticDetails(input, appLog);
    expect(details.logs, contains('"timeBeijing":"2026-12-12T01:22:20.654+08:00"'));
    expect(details.faults, contains('"timeBeijing":"2026-12-12T01:22:20.654+08:00"'));
    expect(details.faults, contains(stack));
    expect(details.build, contains('2026-12-12T01:22:20.000+08:00'));
    expect(details.build, contains('fix14-20261211T172220Z-abcdef12'));
    expect(input['systemFaults'], faults);
  });

  test('large diagnostic workers leave the caller responsive and preserve full exports', () async {
    const secret = 'private-provider-node';
    final input = <String, dynamic>{...report,
      'coreLogs': jsonEncode(List.generate(2000, (i) => {
        'time': 1797009740654 + i, 'level': 'warning',
        'text': '[TCP] dial $secret 198.51.100.1:443 -> private.example.com:443 '
            'error: network is unreachable',
      })),
      'systemFaults': jsonEncode({'state': 'watching', 'events': [{
        'event': 'APP_CRASH', 'logs': [{'status': 'collected',
          'text': '#00 pc 0x1234 libapp.so (CrashFunction+16)\n'
              '${List.filled(20000, 'stack line\n').join()}'
              '#99 pc 0xbeef libentry.so (CompleteTailFunction+64)\n'
              'token=worker-secret',
        }],
      }]}),
    };
    var completed = false;
    final previewTask = prepareDiagnosticPreview(input, raw, names: [secret])
        .whenComplete(() => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(completed, isFalse, reason: 'full redaction must run away from the caller');
    var ticks = 0;
    final heartbeat = Timer.periodic(const Duration(milliseconds: 1), (_) => ticks++);
    late DiagnosticPreview preview;
    try {
      preview = await previewTask;
    } finally {
      heartbeat.cancel();
    }
    expect(ticks, greaterThan(0));
    expect(preview.truncated, isTrue);
    expect(preview.logs.length + preview.faults.length + preview.build.length, lessThanOrEqualTo(12000));
    final visible = '${preview.logs}\n${preview.faults}\n${preview.build}';
    expect(visible, contains('CrashFunction+16'));
    expect(visible, contains('CompleteTailFunction+64'));
    for (final value in [secret, 'worker-secret', '198.51.100.1', 'private.example.com']) {
      expect(visible, isNot(contains(value)), reason: value);
    }
    for (final redact in [false, true]) {
      final actual = await prepareDiagnosticText(input, raw, at: at, redact: redact, names: [secret]);
      expect(actual, diagnosticText(input, raw, at: at, redact: redact, names: [secret]));
    }
    expect(input['systemFaults'], contains('worker-secret'));
  });

  test('redacts escaped and truncated JSON values', () {
    final out = redactDiagnostics('''view={"node":"old \\"node\\" name","sessionId":"$session"}
view={"password":"truncated-secret
''');
    expect(out, isNot(contains('old')));
    expect(out, isNot(contains(session)));
    expect(out, isNot(contains('truncated-secret')));
  });
}
