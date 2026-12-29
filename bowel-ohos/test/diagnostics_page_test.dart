import 'dart:async';
import 'dart:convert';

import 'package:bowel/app/core.dart';
import 'package:bowel/app/diagnostics.dart';
import 'package:bowel/app/i18n.dart';
import 'package:bowel/app/state.dart';
import 'package:bowel/pages/diag.dart';
import 'package:bowel/pages/frame.dart';
import 'package:bowel/pages/routing.dart' show pushPage;
import 'package:bowel/pages/sheet.dart';
import 'package:bowel/ui/atoms.dart' show IconBox;
import 'package:bowel/ui/skin.dart';
import 'package:flutter/material.dart' show MaterialApp;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestApp extends AppState {
  final messages = <String>[];

  @override
  void say(String text, {int ms = 1600}) => messages.add(text);
}

Widget _host(_TestApp app, {bool dark = false}) => MaterialApp(
  home: Skin(
    look: Look.of('christmas', dark),
    child: Frame(
      data: const FrameData(top: 0, barInset: 0, nativeBar: false, homeIndicator: 0, form: WindowForm.phone),
      child: Column(children: [
        Expanded(child: Stack(fit: StackFit.expand, children: [
          Navigator(
            key: app.settingsNav,
            onGenerateRoute: (_) => PageRouteBuilder<void>(pageBuilder: (_, _, _) =>
              Builder(builder: (context) => Center(
                child: GestureDetector(onTap: () => pushPage(context, DiagPage(app: app)), child: const Text('Open diagnostics')),
              )),
            ),
          ),
          ListenableBuilder(listenable: app, builder: (_, _) => SheetHost(app: app)),
        ])),
        const SizedBox(height: 48, child: Center(child: Text('Settings navigation'))),
      ]),
    ),
  ),
);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late _TestApp app;
  late Map<String, dynamic> report;
  late List<MethodCall> coreCalls;
  late List<Map> saved;
  late String raw;
  var unavailable = false;
  bool? clearReply = true;
  Completer<void>? clearGate;
  Completer<void>? saveGate;
  const originalRaw = 'private.example.com token=diagnostic-secret\n';
  const build = '{"buildId":"test-build-14","sourceId":"aa12bb34cc56dd78","limits":{"logBytes":262144}}';
  String faults(String text, {String state = 'watching', String error = ''}) => jsonEncode({
    'state': state, 'error': error, 'limits': {'events': 8, 'logBytes': 262144},
    'events': text.isEmpty ? [] : [{
      'id': 'test-fault', 'event': 'APP_CRASH', 'receivedAt': '2026-12-12T09:20:07Z',
      'params': {'token': 'fault-params-secret'}, 'logs': [
        {'path': '/data/storage/el2/base/cache/FakeUser/cppcrash.log', 'status': 'collected', 'text': text, 'bytes': text.length, 'truncated': false},
        {'path': '/data/storage/el2/base/cache/FakeUser/missing.log', 'status': 'missing', 'text': '', 'bytes': 0, 'truncated': false},
      ],
    }],
  });

  setUp(() {
    language = 'en';
    Core.instance.live = true;
    app = _TestApp();
    report = {
      'status': 'running', 'state': 'on', 'bgTask': 'running',
      'entryLaunch': jsonEncode({'lastExitReason': 3,
        'lastExitDetailInfo': {'timestamp': 1797009740654}}),
      'dataPlane': 'stage=ready tunFd=32', 'control': 'tcp', 'logs': 1,
      'coreLogs': '[{"level":"warning","text":"dial DIRECT error: network is unreachable"}]',
    };
    coreCalls = [];
    saved = [];
    raw = originalRaw;
    unavailable = false;
    clearReply = true;
    clearGate = null;
    saveGate = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('bowel/core'), (call) async {
      coreCalls.add(call);
      if (unavailable && call.method == 'diagReport') throw PlatformException(code: 'READ_FAILED');
      if (call.method == 'diagClear') {
        final gate = clearGate;
        if (gate != null) await gate.future;
        if (clearReply == true) {
          raw = '';
          report = {...report, 'logs': 0, 'coreLogs': '[]',
            if (report.containsKey('vpnEvents')) 'vpnEvents': '',
            if (report.containsKey('systemFaults')) 'systemFaults': faults(''),
          };
        }
        return clearReply;
      }
      return switch (call.method) {
        'diagReport' => jsonEncode(call.arguments is Map && (call.arguments as Map)['summary'] == true
            ? {for (final key in ['state', 'recovering', 'bgTask', 'entryLaunch']) if (report.containsKey(key)) key: report[key]}
            : report),
        'diagLog' => raw,
        _ => null,
      };
    });
    binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('bowel/shell'), (call) async {
      if (call.method == 'saveTextFile') {
        saved.add(call.arguments as Map);
        final gate = saveGate;
        if (gate != null) await gate.future;
        return '/saved/report.txt';
      }
      return null;
    });
  });

  tearDown(() {
    Core.instance.live = false;
    language = 'zh';
    binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('bowel/core'), null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('bowel/shell'), null);
    app.dispose();
  });

  Future<void> finishProcessing(WidgetTester tester, {int saveCount = 0}) async {
    // Worker isolates use real time; fake pumpAndSettle does not await them.
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      await tester.pumpAndSettle();
      final loading = find.text('Loading status…').evaluate().isNotEmpty;
      if (!loading && saved.length >= saveCount) break;
      if (DateTime.now().isAfter(deadline)) fail('Diagnostic processing did not finish');
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    }
  }

  Future<void> open(WidgetTester tester, {bool dark = false, double width = 390}) async {
    await tester.binding.setSurfaceSize(Size(width, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_host(app, dark: dark));
    await tester.tap(find.text('Open diagnostics'));
    await tester.pumpAndSettle();
  }

  Future<void> details(WidgetTester tester) async {
    await tester.ensureVisible(find.text('Technical details'));
    await tester.tap(find.text('Technical details'));
    await finishProcessing(tester);
  }

  Future<void> confirmClear(WidgetTester tester) async {
    await tester.ensureVisible(find.text('Clear diagnostic log'));
    await tester.tap(find.text('Clear diagnostic log'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear'));
    if (clearGate == null) {
      await finishProcessing(tester);
    } else {
      await tester.pumpAndSettle();
    }
  }

  testWidgets('diagnostics stays in settings with one report action and no extra toolbar controls', (tester) async {
    await open(tester);
    expect(find.text('Diagnostics'), findsOneWidget);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('Running'), findsOneWidget);
    expect(find.text('App crashed'), findsOneWidget);
    expect(find.textContaining('tunFd'), findsNothing);
    expect(find.textContaining('private.example.com'), findsNothing);
    expect(find.text('Check again'), findsNothing);
    expect(find.text('Copy report'), findsNothing);
    expect(find.text('Hide sensitive information'), findsNothing);
    expect(find.text('Clear diagnostic log'), findsNothing);
    expect(find.text('Export diagnostic report'), findsOneWidget);
    expect(coreCalls.where((call) => call.method == 'diagLog'), isEmpty);
    expect(coreCalls.where((call) => call.method == 'diagReport').single.arguments, {'summary': true});
    final skin = Skin.of(tester.element(find.text('Connected')));
    expect(skin.id, 'christmas');
    expect(skin.accent, Look.of('christmas', false).accent);
    expect(find.text('Settings navigation').hitTestable(), findsOneWidget);
    expect(app.settingsNav.currentState!.canPop(), isTrue);
    expect(Navigator.of(tester.element(find.text('Connected')), rootNavigator: true).canPop(), isFalse);
    expect(tester.takeException(), isNull);
    await tester.tap(find.bySemanticsLabel('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Open diagnostics'), findsOneWidget);
  });

  testWidgets('returning to diagnostics refreshes the latest report and platform exit record', (tester) async {
    await open(tester);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('App crashed'), findsOneWidget);
    expect(find.text('2026-12-12 01:22:20'), findsOneWidget);
    final readCount = coreCalls.where((call) => call.method == 'diagReport').length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    report = {...report, 'state': 'off', 'bgTask': 'off',
      'entryLaunch': jsonEncode({'lastExitReason': 9,
        'lastExitDetailInfo': {'timestamp': 1797013340654}})};
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(coreCalls.where((call) => call.method == 'diagReport').length, readCount + 1);
    expect(find.text('Disconnected'), findsOneWidget);
    expect(find.text('Not running'), findsOneWidget);
    expect(find.text('Closed by user'), findsOneWidget);
    expect(find.text('2026-12-12 02:22:20'), findsOneWidget);
    expect(find.text('App crashed'), findsNothing);
  });

  testWidgets('returning to technical details reloads current logs without changing exit records', (tester) async {
    await open(tester);
    await details(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    raw = 'new diagnostic event after background';
    report = {...report, 'coreLogs': '[]'};
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await finishProcessing(tester);
    expect(find.textContaining('new diagnostic event after background'), findsOneWidget);
    expect(report['entryLaunch'], contains('"lastExitReason":3'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('diagnostics shows the missing probe URL while VPN control is on', (tester) async {
    report = {...report, 'state': 'target_missing', 'control': 'on'};
    await open(tester, width: 360);
    expect(find.text('Probe URL not set'), findsOneWidget);
    expect(find.text('Connected'), findsNothing);
    expect(find.text('Reconnecting'), findsNothing);
  });

  testWidgets('a stopped VPN is a readable state, not a red failed check', (tester) async {
    report = {...report, 'status': 'off', 'state': 'off', 'bgTask': 'off', 'entryLaunch': ''};
    await open(tester, dark: true);
    expect(find.text('Disconnected'), findsOneWidget);
    expect(find.text('Not running'), findsOneWidget);
    expect(find.text('No exit record'), findsOneWidget);
    expect(Skin.of(tester.element(find.text('Disconnected'))).isDark, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed reads show unavailable and keep report export available', (tester) async {
    unavailable = true;
    await open(tester);
    expect(find.text('Could not load diagnostics'), findsOneWidget);
    expect(find.text('Unknown'), findsNWidgets(3));
    expect(find.text('Disconnected'), findsNothing);
    expect(coreCalls.any((call) => call.method == 'selfCheck'), isFalse);
    await tester.tap(find.text('Export diagnostic report'));
    await tester.pumpAndSettle();
    expect(find.text('Redacted report (recommended)'), findsOneWidget);
    await tester.tap(find.text('Redacted report (recommended)'));
    await finishProcessing(tester, saveCount: 1);
    expect(saved, hasLength(1));
  });

  testWidgets('one export action offers redacted and full reports without a persistent switch', (tester) async {
    await open(tester);
    await tester.tap(find.text('Export diagnostic report'));
    await tester.pumpAndSettle();
    expect(saved, isEmpty);
    expect(find.text('Redacted report (recommended)'), findsOneWidget);
    expect(find.text('Full report'), findsOneWidget);
    await tester.tap(find.text('Redacted report (recommended)'));
    await finishProcessing(tester, saveCount: 1);
    expect(saved.first['name'], contains('-redacted-'));
    expect(saved.first['text'], isNot(contains('diagnostic-secret')));
    expect(saved.first['text'], isNot(contains('private.example.com')));
    expect(saved.first['text'], contains('network is unreachable'));
    await tester.tap(find.text('Export diagnostic report'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Full report'));
    await finishProcessing(tester, saveCount: 2);
    expect(saved, hasLength(2));
    expect(saved.last['name'], contains('-full-'));
    expect(saved.last['text'], contains(originalRaw));
    expect(app.messages.last, 'Report saved');
  });

  testWidgets('clearing refreshes both logs in place and keeps platform exit records', (tester) async {
    await open(tester);
    await details(tester);
    expect(find.textContaining('--- core logs (UTC+8) ---'), findsOneWidget);
    expect(Skin.of(tester.element(find.textContaining('--- core logs (UTC+8) ---'))).id, 'christmas');
    expect(find.text('Copy report'), findsNothing);
    expect(find.textContaining('diagnostic-secret'), findsNothing);
    await tester.ensureVisible(find.text('Clear diagnostic log'));
    await tester.tap(find.text('Clear diagnostic log'));
    await tester.pumpAndSettle();
    expect(coreCalls.any((call) => call.method == 'diagClear'), isFalse);
    expect(find.text('Only logs are cleared. Connection status and system exit records are kept.'), findsOneWidget);
    await tester.tap(find.text('Clear'));
    await finishProcessing(tester);
    expect(coreCalls.any((call) => call.method == 'diagClear'), isTrue);
    expect(find.text('Technical details'), findsOneWidget);
    expect(find.text('No record'), findsOneWidget);
    expect(find.textContaining('network is unreachable'), findsNothing);
    expect(app.messages.last, 'Cleared');
    final back = find.byWidgetPredicate((widget) => widget is IconBox && widget.flip);
    expect(back.hitTestable(), findsOneWidget);
    expect(tester.widget<IconBox>(back).label, 'Back');
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(find.text('App crashed'), findsOneWidget);
    expect(find.text('Connected'), findsOneWidget);
  });

  testWidgets('technical details redact faults and build info before limiting the preview', (tester) async {
    final stack = '''#00 pc 0x1234abcd /data/storage/el1/bundle/libs/arm64/libapp.so (CrashFunction+16) (BuildId: aabbccddeeff0011)
#01 pc 0xbeef /system/lib64/libflutter.so (flutter::Shell::Run+32)
at run (/Users/FakeUser/project/diag.dart:249:7)
${List.filled(16000, 'x').join()}
#99 pc 0xfaceb00c /data/storage/el1/bundle/libs/arm64/libentry.so (CompleteTailFunction+64)
https://private.example.com/sub?token=fault-url-secret token=fault-stack-secret
''';
    report = {...report, 'systemFaults': faults(stack), 'diagnosticBuild': build,
      'vpnEvents': 'stopTunnel begin token=vpn-event-secret'};
    final faultRaw = report['systemFaults'] as String;
    await open(tester);
    expect(find.text('Connected'), findsOneWidget);
    expect(find.text('System fault logs'), findsNothing);
    await details(tester);
    expect(find.text('System fault logs'), findsOneWidget);
    // SubPage builds ListView children lazily; scroll past the long stack to
    // verify the independent build section is reachable and still has content.
    expect(find.text('Showing recent entries. Export includes all collected information.'), findsOneWidget);
    final texts = tester.widgetList<Text>(find.byType(Text)).map((text) => text.data ?? '').toSet();
    final scroll = find.byType(Scrollable).last;
    await tester.scrollUntilVisible(find.text('Build information'), 600, scrollable: scroll);
    await tester.pumpAndSettle();
    expect(find.text('Build information').hitTestable(), findsOneWidget);
    expect(find.textContaining('test-build-14'), findsOneWidget);
    texts.addAll(tester.widgetList<Text>(find.byType(Text)).map((text) => text.data ?? ''));
    final visible = texts.join('\n');
    for (final secret in ['FakeUser', 'fault-stack-secret', 'fault-url-secret', 'fault-params-secret', 'private.example.com', 'diagnostic-secret', 'vpn-event-secret']) {
      expect(visible, isNot(contains(secret)), reason: secret);
    }
    for (final marker in ['0x1234abcd', 'CrashFunction+16', 'aabbccddeeff0011', 'libapp.so',
      'diag.dart:249:7', 'CompleteTailFunction+64', '"status":"missing"', 'test-build-14', 'aa12bb34cc56dd78',
      'network is unreachable', '--- vpn lifecycle (UTC+8) ---', 'stopTunnel begin']) {
      expect(visible, contains(marker), reason: marker);
    }
    final previewLength = texts
        .where((text) => text.startsWith('--- core logs (UTC+8) ---') || text.startsWith('{"state":') || text.startsWith('{\n'))
        .fold<int>(0, (sum, text) => sum + text.length);
    expect(previewLength, lessThanOrEqualTo(12000));
    await tester.tap(find.byWidgetPredicate((widget) => widget is IconBox && widget.flip));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export diagnostic report'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Full report'));
    await finishProcessing(tester, saveCount: 1);
    expect(saved.single['text'], contains('systemFaults=$faultRaw\n'));
    expect(saved.single['text'], contains('CompleteTailFunction+64'));
    expect(saved.single['text'], contains('fault-stack-secret'));
    expect(saved.single['text'], contains('diagnosticBuild=$build\n'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('clear removes cached faults and VPN events while keeping build and exit metadata', (tester) async {
    report = {...report, 'systemFaults': faults('#00 pc 0x1234 libapp.so (CrashFunction+16)'),
      'diagnosticBuild': build, 'vpnEvents': 'stopTunnel begin'};
    final launch = report['entryLaunch'];
    await open(tester);
    await details(tester);
    expect(find.textContaining('CrashFunction+16'), findsOneWidget);
    await confirmClear(tester);
    expect(find.text('No record'), findsOneWidget);
    expect(find.text('System fault logs'), findsNothing);
    expect(find.textContaining('CrashFunction+16'), findsNothing);
    expect(find.textContaining('stopTunnel begin'), findsNothing);
    expect(find.text('Build information'), findsOneWidget);
    expect(find.textContaining('test-build-14'), findsOneWidget);
    expect(report['diagnosticBuild'], build);
    expect(report['entryLaunch'], launch);
    expect(app.messages.last, 'Cleared');
    expect(tester.takeException(), isNull);
  });

  for (final state in ['unavailable', 'error']) {
    testWidgets('watcher $state remains visible as diagnostics after clearing logs', (tester) async {
      raw = '';
      report = {...report, 'coreLogs': '[]', 'systemFaults': faults('', state: state, error: 'watcher $state')};
      clearReply = false;
      await open(tester);
      await details(tester);
      expect(find.text('System fault logs'), findsOneWidget);
      expect(find.textContaining('watcher $state'), findsOneWidget);
      expect(find.text('No record'), findsNothing);
      expect(find.textContaining('"status":"missing"'), findsNothing);
      await confirmClear(tester);
      expect(app.messages.last, 'Could not clear the log');
      expect(find.textContaining('watcher $state'), findsOneWidget);
    });
  }

  testWidgets('return during clear keeps export disabled until the host finishes', (tester) async {
    clearGate = Completer<void>();
    await open(tester);
    await details(tester);
    await confirmClear(tester);
    expect(coreCalls.where((call) => call.method == 'diagClear'), hasLength(1));
    await tester.tap(find.byWidgetPredicate((widget) => widget is IconBox && widget.flip));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export diagnostic report'));
    await tester.pumpAndSettle();
    expect(find.text('Full report'), findsNothing);
    expect(saved, isEmpty);
    clearGate!.complete();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Export diagnostic report'));
    await tester.pumpAndSettle();
    expect(find.text('Full report'), findsOneWidget);
    app.closeSheet();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a pending export blocks another export and access to clear', (tester) async {
    saveGate = Completer<void>();
    await open(tester);
    await tester.tap(find.text('Export diagnostic report'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Full report'));
    await finishProcessing(tester, saveCount: 1);
    expect(saved, hasLength(1));
    await tester.tap(find.text('Export diagnostic report'));
    await tester.ensureVisible(find.text('Technical details'));
    await tester.tap(find.text('Technical details'));
    await tester.pumpAndSettle();
    expect(find.text('Full report'), findsNothing);
    expect(find.text('Clear diagnostic log'), findsNothing);
    expect(saved, hasLength(1));
    expect(coreCalls.where((call) => call.method == 'diagClear'), isEmpty);
    saveGate!.complete();
    await tester.pumpAndSettle();
    expect(app.messages.last, 'Report saved');
    expect(tester.takeException(), isNull);
  });

  for (final reply in [false, null]) {
    testWidgets('host clear result $reply preserves old logs and never reports success', (tester) async {
      clearReply = reply;
      await open(tester);
      await details(tester);
      await confirmClear(tester);
      expect(app.messages.last, 'Could not clear the log');
      expect(find.textContaining('network is unreachable'), findsOneWidget);
      expect(find.text('Technical details'), findsOneWidget);
    });
  }

  testWidgets('an unavailable host cannot report a successful log clear', (tester) async {
    await open(tester);
    await details(tester);
    Core.instance.live = false;
    await confirmClear(tester);
    expect(app.messages.last, 'Could not clear the log');
    expect(coreCalls.any((call) => call.method == 'diagClear'), isFalse);
  });

  testWidgets('four languages render at small phone width without raw status codes', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final lang in ['zh', 'zh-Hant', 'en', 'ja']) {
      language = lang;
      await tester.pumpWidget(_host(app));
      await tester.tap(find.text('Open diagnostics'));
      await tester.pumpAndSettle();
      expect(find.text(tr('诊断', 'Diagnostics')), findsOneWidget);
      expect(find.text(diagnosticConnectionState(report)), findsOneWidget);
      expect(tester.takeException(), isNull, reason: lang);
      await tester.tap(find.text(tr('导出诊断报告', 'Export diagnostic report')));
      await tester.pumpAndSettle();
      expect(find.text(tr('完整报告', 'Full report')), findsOneWidget);
      app.closeSheet();
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel(tr('返回', 'Back')));
      await tester.pumpAndSettle();
    }
  });
}
