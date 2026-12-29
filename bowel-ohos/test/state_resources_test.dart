import 'dart:async';
import 'dart:convert';

import 'package:bowel/app/core.dart';
import 'package:bowel/app/sample.dart' as data;
import 'package:bowel/app/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestApp extends AppState {
  @override
  Future<void> takeLink() async {}
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('bowel/core');
  late List<String> calls;
  late Map<String, Object?> view;
  Future<String>? pendingView, pendingAdd;

  setUp(() {
    calls = [];
    pendingView = pendingAdd = null;
    view = {'vpn': 'off', 'language': 'en'};
    Core.instance.live = false;
    Core.instance.onEmit = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'call') {
        final method = (call.arguments as Map)['method'] as String;
        calls.add(method);
        if (method == 'view') return pendingView == null ? jsonEncode(view) : await pendingView!;
        if (method == 'addProvider' && pendingAdd != null) return await pendingAdd!;
        return 'null';
      }
      return null;
    });
  });

  tearDown(() {
    Core.instance.live = false;
    Core.instance.onEmit = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  testWidgets('disposing state cancels delayed UI work and releases input controllers', (tester) async {
    final app = _TestApp();
    app.test();
    app.testProvider();
    app.say('temporary');
    expect(app.testing, isTrue);
    app.dispose();
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
    expect(() => app.setupField.addListener(() {}), throwsFlutterError);
    expect(() => app.providerField.addListener(() {}), throwsFlutterError);
  });

  testWidgets('disposing state releases its core callback and pending connection sweeps', (tester) async {
    final app = _TestApp();
    await app.attachCore();
    await tester.pumpAndSettle();
    final at = DateTime.now().millisecondsSinceEpoch;
    Core.instance.onEmit!('conns', [{
      'id': 'closed-1', 'host': 'sample.example', 'status': 'closed',
      'start': at - 1000, 'end': at,
    }]);
    expect(data.conns, hasLength(1));
    app.dispose();
    expect(Core.instance.onEmit, isNull);
    await tester.pump(const Duration(minutes: 3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('disposing an old state cannot detach a newer core callback', (tester) async {
    final first = _TestApp();
    await first.attachCore();
    await tester.pumpAndSettle();
    final second = _TestApp();
    await second.attachCore();
    await tester.pumpAndSettle();
    final current = Core.instance.onEmit;
    first.dispose();
    expect(Core.instance.onEmit, same(current));
    second.dispose();
    expect(Core.instance.onEmit, isNull);
  });

  testWidgets('background ticks and connections skip UI work and resume restores live updates', (tester) async {
    final app = _TestApp();
    await app.attachCore();
    await tester.pumpAndSettle();
    var notifications = 0;
    app.addListener(() => notifications++);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    final stack = data.trafficStack;
    final connections = data.conns;
    final logsBefore = calls.where((method) => method == 'logsDelta').length;
    for (var i = 0; i < 20; i++) {
      Core.instance.onEmit!('tick', {'down': 123, 'up': 456});
      Core.instance.onEmit!('conns', [{'id': 'background', 'host': 'sample.example', 'status': 'active'}]);
    }
    Core.instance.onEmit!('view', view);
    await tester.pump();
    expect(data.trafficStack, same(stack));
    expect(data.conns, same(connections));
    expect(calls.where((method) => method == 'logsDelta').length, logsBefore);
    expect(notifications, 1, reason: 'only the real connection state may notify while hidden');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    Core.instance.onEmit!('tick', {'down': 123, 'up': 456});
    Core.instance.onEmit!('conns', [{'id': 'foreground', 'host': 'sample.example', 'status': 'active'}]);
    await tester.pump();
    expect(data.trafficStack, isNot(same(stack)));
    expect(data.conns.single.id, 'foreground');
    expect(calls.where((method) => method == 'logsDelta').length, logsBefore + 1);
    app.dispose();
  });

  testWidgets('resuming an active connection detail does not start a closed-row sweep', (tester) async {
    final app = _TestApp();
    await app.attachCore();
    await tester.pumpAndSettle();
    Core.instance.onEmit!('conns', [{'id': 'active', 'host': 'sample.example', 'status': 'active'}]);
    app.openConn = 0;
    var sweeps = 0;
    runZoned(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }, zoneSpecification: ZoneSpecification(createTimer: (self, parent, zone, delay, callback) {
      if (delay == const Duration(seconds: 10)) sweeps++;
      return parent.createTimer(zone, delay, callback);
    }));
    await tester.pumpAndSettle();
    expect(sweeps, 0);
    expect(data.conns.single.id, 'active');
    app.dispose();
  });

  testWidgets('provider tones stay in node order when grouped in one pass', (tester) async {
    final app = _TestApp();
    await app.attachCore();
    await tester.pumpAndSettle();
    Core.instance.onEmit!('view', <String, Object?>{
      'vpn': 'off', 'nodes': [
        for (var i = 0; i < 5000; i++) {'name': 'node-$i', 'provider': 'provider-${i % 100}', 'providerName': 'Provider ${i % 100}', 'tested': true, 'delay': (i * 23) % 1000},
      ],
      'providers': [
        for (var i = 0; i < 100; i++) {'id': 'provider-$i', 'name': 'Provider $i', 'nodes': 50, 'kind': 'subscription'},
        {'id': 'empty', 'name': 'Empty', 'nodes': 0, 'kind': 'subscription'},
      ],
    });
    for (var i = 0; i < 100; i++) {
      expect(data.providers[i].tones, [for (var n = i; n < 5000; n += 100) data.latTone((n * 23) % 1000)]);
    }
    expect(data.providers.last.tones, isEmpty);
    app.dispose();
  });

  testWidgets('a provider import completing after disposal does not touch its released input', (tester) async {
    final app = _TestApp();
    await app.attachCore();
    await tester.pumpAndSettle();
    final pending = Completer<String>();
    pendingAdd = pending.future;
    final added = app.addLink('synthetic-node-link');
    await tester.pump();
    app.dispose();
    pending.complete('null');
    await tester.pump();
    expect(await added, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disposing during an in-flight UI watchdog does not schedule another callback', (tester) async {
    final app = _TestApp();
    view['providers'] = [{'id': 'synthetic', 'name': 'Test', 'nodes': 1, 'enabled': true}];
    await app.attachCore();
    await tester.pumpAndSettle();
    final pending = Completer<String>();
    pendingView = pending.future;
    app.retake();
    await tester.pump(const Duration(seconds: 12));
    expect(calls.where((method) => method == 'view').length, greaterThan(1));
    app.dispose();
    pending.complete('{"vpn":"connecting"}');
    await tester.pump(const Duration(seconds: 40));
    expect(tester.takeException(), isNull);
  });
}
