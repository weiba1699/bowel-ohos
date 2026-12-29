import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bowel/app/core.dart';
import 'package:bowel/app/i18n.dart';
import 'package:bowel/app/sample.dart' as data;
import 'package:bowel/app/state.dart';
import 'package:bowel/board/cards.dart';
import 'package:bowel/board/fly.dart';
import 'package:bowel/ui/atoms.dart';
import 'package:bowel/ui/skin.dart';

class _TestAppState extends AppState {
  @override
  Future<void> takeLink() async {}
}

const _provider = {'id': 'p', 'name': 'Synthetic', 'nodes': 1, 'enabled': true};
const _route = {'id': 'default', 'name': 'Other', 'node': '', 'auto': true};

Widget _board(AppState app, {String skin = 'paper', bool dark = false}) => MediaQuery(
  data: const MediaQueryData(disableAnimations: true),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: Skin(
      look: Look.of(skin, dark),
      child: FlyHost(child: Center(child: ListenableBuilder(
        listenable: app,
        builder: (context, child) => SizedBox(width: 390, child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(height: 64, child: cardView(context, app, 'map', 'normal', '')),
          SizedBox(height: 146, child: cardView(context, app, 'hero', 'normal', '')),
        ])),
      ))),
    ),
  ),
);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('bowel/core');
  late AppState state;
  late Map<String, Object?> view;
  late Future<bool> Function(bool) setVPN;
  Future<Object?> Function()? readView;
  Future<Object?> Function()? importBundle;
  const shell = MethodChannel('bowel/shell');
  final switches = <bool>[];
  final methods = <String>[];

  setUp(() {
    Core.instance.live = false;
    Core.instance.onEmit = null;
    view = {'vpn': 'off', 'language': 'zh', 'providers': [_provider]};
    readView = null;
    importBundle = null;
    switches.clear();
    methods.clear();
    setVPN = (_) async => false;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(shell, (call) async =>
        call.method == 'pickFile' ? 'synthetic.yaml' : null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setVPN') {
        final on = (call.arguments as Map)['on'] as bool;
        switches.add(on);
        return setVPN(on);
      }
      if (call.method == 'call') {
        final method = (call.arguments as Map)['method'] as String;
        methods.add(method);
        if (method == 'view') return jsonEncode(await (readView?.call() ?? Future.value(view)));
        if (method == 'importBundleFile') return jsonEncode(await importBundle!());
        if (method == 'webdavRestore') return '{"ok":true}';
        if (method == 'logs') return '[]';
        return 'null';
      }
      return null;
    });
    state = _TestAppState();
  });

  tearDown(() {
    Core.instance.live = false;
    Core.instance.onEmit = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(shell, null);
    state.dispose();
    language = 'zh';
  });

  void busy() {
    view = {'vpn': 'off', 'language': 'zh', 'vpnError': 'vpn_slot_busy'};
  }

  void push(Map<String, Object?> snapshot) {
    view = snapshot;
    Core.instance.onEmit!('view', view);
  }

  Future<bool> accept(bool want) async {
    view['vpn'] = want ? 'on' : 'off';
    return true;
  }

  testWidgets('setup can wait indefinitely without requesting VPN and start once after enabling', (tester) async {
    view.remove('providers');
    await state.attachCore();
    state.setup = 1;
    await state.submitSetupLink();
    expect(state.setup, 2);
    state.finishSetup(take: true);
    for (var i = 0; i < 50; i++) { state.retake(); }
    await tester.pump();
    expect(state.setup, 0);
    expect(state.waitingProvider, isTrue);
    expect(state.wantOn, isTrue);
    expect(state.pending, isNull);
    for (final p in [
      {..._provider, 'enabled': false},
      {..._provider, 'nodes': 0},
      {..._provider, 'id': ''},
      {..._provider, 'kind': 'composite', 'chain': <String, String>{}, 'error': 'broken'},
    ]) {
      push({'vpn': 'off', 'providers': [p]});
      expect(state.toggle, 'waitingProvider');
      expect(state.wantOn, isTrue);
    }
    await tester.pump(const Duration(minutes: 2));
    expect(switches, isEmpty);
    expect(state.toast, isNull);
    expect(methods.where((m) => m == 'view'), hasLength(2));
    setVPN = accept;
    view = {'vpn': 'off', 'providers': [_provider]};
    state.setProviderEnabled(data.providers.single, true);
    await tester.pump();
    expect(state.waitingProvider, isFalse);
    expect(state.on, isTrue);
    for (var i = 0; i < 10; i++) { push(view); }
    await tester.pump(const Duration(seconds: 40));
    expect(switches, [true]);
  });

  testWidgets('skipping setup and merely adding a Provider do not opt into connection', (tester) async {
    view['providers'] = [];
    await state.attachCore();
    state.finishSetup(take: false);
    await state.addLink('synthetic');
    push({'vpn': 'off', 'providers': [_provider]});
    await tester.pump(const Duration(seconds: 40));
    expect(state.toggle, 'off');
    expect(switches, isEmpty);
  });

  testWidgets('local wait is visible and cancellable without starting or stopping a VPN', (tester) async {
    view['providers'] = [];
    await state.attachCore();
    await tester.pumpWidget(_board(state, skin: 'christmas', dark: true));
    await tester.tap(find.byType(Toggle));
    await tester.pump();
    expect(find.text('等待 Provider'), findsNWidgets(2));
    expect(find.text('添加或启用 Provider 后自动连接'), findsOneWidget);
    expect(state.on, isFalse);
    await tester.tap(find.byType(Toggle));
    await tester.pump();
    expect(state.wantOn, isFalse);
    push({'vpn': 'off', 'providers': [_provider]});
    await tester.pump(const Duration(seconds: 40));
    expect(state.toggle, 'off');
    expect(switches, isEmpty);
  });

  for (final method in ['addProvider', 'addFile', 'webdavRestore']) {
    testWidgets('$method refreshes the awaited Provider even if the push was missed', (tester) async {
      view['providers'] = [];
      await state.attachCore();
      state.retake();
      await tester.pump();
      expect(switches, isEmpty);
      view = {'vpn': 'off', 'providers': [_provider]};
      setVPN = accept;
      if (method == 'addProvider') {
        await state.addLink('synthetic');
      } else if (method == 'addFile') {
        await state.addFile();
      } else {
        await state.ask(method);
      }
      await tester.pump();
      expect(methods, contains(method));
      expect(switches, [true]);
      await tester.pump(const Duration(seconds: 40));
    });
  }

  testWidgets('a valid in-use config can load its remote nodes only after startup', (tester) async {
    view['providers'] = [{..._provider, 'nodes': 0, 'routing': {'inUse': true, 'remote': 1, 'groups': 1}}];
    await state.attachCore();
    state.finishSetup(take: true);
    await tester.pump(const Duration(seconds: 40));
    expect(switches, [true]);
  });

  testWidgets('file import checks the replacement view and waits through empty or disabled snapshots', (tester) async {
    await state.attachCore();
    importBundle = () async {
      view = {'vpn': 'off', 'providers': []};
      return {'ok': true};
    };
    await state.ask('importBundleFile');
    await tester.pump();
    expect(state.waitingProvider, isTrue);
    push({'vpn': 'off', 'providers': [{..._provider, 'enabled': false}]});
    await tester.pump(const Duration(seconds: 40));
    expect(switches, isEmpty);
    setVPN = accept;
    push({'vpn': 'off', 'providers': [_provider]});
    push(view);
    await tester.pump(const Duration(seconds: 40));
    expect(switches, [true]);
  });

  testWidgets('a cancelled wait invalidates the running import even if ready arrives first', (tester) async {
    view['providers'] = [];
    await state.attachCore();
    state.finishSetup(take: true);
    await tester.pump();
    final reply = Completer<Object?>();
    importBundle = () => reply.future;
    final importing = state.ask('importBundleFile');
    push({'vpn': 'off', 'providers': [_provider]});
    await tester.pump();
    expect(switches, isEmpty);
    state.toggleTake();
    reply.complete({'ok': true});
    await importing;
    await tester.pump(const Duration(seconds: 40));
    expect(state.wantOn, isFalse);
    expect(switches, isEmpty);
  });

  testWidgets('a rolled-back import and stale refresh cannot start a waiting connection', (tester) async {
    view['providers'] = [];
    await state.attachCore();
    final stale = Completer<Object?>();
    readView = () => stale.future;
    state.toggleTake();
    await tester.pump();
    readView = null;
    importBundle = () async {
      push({'vpn': 'off', 'providers': [_provider]});
      view = {'vpn': 'off', 'providers': []};
      throw PlatformException(code: 'rollback');
    };
    await state.ask('importBundleFile');
    stale.complete({'vpn': 'off', 'providers': [_provider]});
    await tester.pump(const Duration(seconds: 40));
    expect(state.toggle, 'waitingProvider');
    expect(switches, isEmpty);
    push({'vpn': 'off', 'providers': [_provider]});
    await tester.pump(const Duration(seconds: 40));
    expect(switches, [true]);
  });

  testWidgets('an older view returned after a successful empty overwrite cannot start VPN', (tester) async {
    view['providers'] = [];
    await state.attachCore();
    final before = Completer<Object?>();
    readView = () => before.future;
    state.toggleTake();
    await tester.pump();
    readView = null;
    importBundle = () async => {'ok': true};
    await state.ask('importBundleFile');
    before.complete({'vpn': 'off', 'providers': [_provider]});
    await tester.pump(const Duration(seconds: 40));
    expect(switches, isEmpty);
    expect(state.toggle, 'waitingProvider');
    state.toggleTake();
  });

  testWidgets('an import begun during shutdown cannot reverse the completed shutdown', (tester) async {
    view['vpn'] = 'on';
    await state.attachCore();
    final closing = Completer<bool>();
    setVPN = (_) => closing.future;
    state.toggleTake();
    final reply = Completer<Object?>();
    importBundle = () => reply.future;
    final importing = state.ask('importBundleFile');
    view['vpn'] = 'off';
    closing.complete(true);
    await tester.pump();
    reply.complete({'ok': true});
    await importing;
    await tester.pump(const Duration(seconds: 40));
    expect(state.wantOn, isFalse);
    expect(switches, [false]);
  });

  for (final (vpn, label) in [('degraded', '重连中'), ('target_missing', '未设置探测地址')]) {
    testWidgets('$vpn before the start response clears pending and can be switched off', (tester) async {
      await state.attachCore();
      final starting = Completer<bool>();
      setVPN = (want) => want ? starting.future : accept(false);
      state.retake();
      await tester.pump();
      expect(state.pending, 'take');
      push({...view, 'vpn': vpn});
      expect(state.on, isTrue);
      expect(state.vpnLabel, label);
      expect(state.pending, isNull);
      for (var i = 0; i < 10; i++) {
        push(view);
        state.retake();
      }
      await tester.pump(const Duration(seconds: 40));
      expect(switches, [true]);
      expect(methods.where((m) => m == 'view'), hasLength(1));
      state.toggleTake();
      await tester.pump();
      starting.complete(false);
      await tester.pump(const Duration(seconds: 40));
      expect(state.toggle, 'off');
      expect(switches, [true, false]);
    });
  }

  testWidgets('only a successful file import while off requests a connection', (tester) async {
    await state.attachCore();
    final calls = <bool>[];
    setVPN = (on) async {
      calls.add(on);
      view['vpn'] = 'on';
      return true;
    };
    importBundle = () async => {'ok': false};
    await state.ask('importBundleFile');
    expect(calls, isEmpty);
    importBundle = () async => {'ok': true};
    await state.ask('importBundleFile');
    await tester.pump();
    expect(state.on, isTrue);
    await state.ask('importBundleFile');
    await tester.pump(const Duration(seconds: 40));
    expect(calls, [true]);
  });

  testWidgets('a late file import cannot undo an explicit disconnect', (tester) async {
    await state.attachCore();
    final reply = Completer<Object?>();
    importBundle = () => reply.future;
    final calls = <bool>[];
    setVPN = (on) async {
      calls.add(on);
      view['vpn'] = on ? 'on' : 'off';
      return true;
    };
    final importing = state.ask('importBundleFile');
    state.toggleTake();
    await tester.pump();
    state.toggleTake();
    await tester.pump();
    reply.complete({'ok': true});
    await importing;
    await tester.pump(const Duration(seconds: 40));
    expect(calls, [true, false]);
  });

  testWidgets('repeated retries share the current on request', (tester) async {
    await state.attachCore();
    final reply = Completer<bool>();
    var calls = 0;
    setVPN = (_) { calls++; return reply.future; };
    for (var i = 0; i < 50; i++) { state.retake(); }
    await tester.pump();
    expect(calls, 1);
    view = {'vpn': 'on', 'language': 'zh'};
    Core.instance.onEmit!('view', view);
    reply.complete(true);
    await tester.pump();
    expect(state.on, isTrue);
    expect(state.pending, isNull);
    await tester.pump(const Duration(seconds: 40));
  });

  testWidgets('an old off push cannot replace an in-flight on intent', (tester) async {
    await state.attachCore();
    final first = Completer<bool>();
    final calls = <bool>[];
    setVPN = (on) { calls.add(on); return calls.length == 1 ? first.future : Future.value(true); };
    state.retake();
    await tester.pump();
    Core.instance.onEmit!('view', view);
    expect(state.wantOn, isTrue);
    expect(state.pending, 'take');
    state.toggleTake();
    await tester.pump();
    expect(calls, [true, false]);
    first.complete(false);
    await tester.pump();
    expect(state.wantOn, isFalse);
    await tester.pump(const Duration(seconds: 40));
  });

  testWidgets('a watchdog query cannot settle a newer switch request', (tester) async {
    await state.attachCore();
    final first = Completer<bool>();
    final second = Completer<bool>();
    final oldView = Completer<Object?>();
    var calls = 0;
    setVPN = (_) => ++calls == 1 ? first.future : second.future;
    state.retake();
    await tester.pump();
    readView = () => oldView.future;
    await tester.pump(const Duration(seconds: 12));
    state.toggleTake();
    await tester.pump();
    oldView.complete({'vpn': 'on', 'language': 'zh'});
    await tester.pump();
    expect(state.wantOn, isFalse);
    expect(state.pending, 'take');
    readView = null;
    first.complete(false);
    second.complete(true);
    await tester.pump();
    expect(state.on, isFalse);
    expect(state.pending, isNull);
    await tester.pump(const Duration(seconds: 40));
  });

  testWidgets('50 foreground and background cycles never submit VPN operations', (tester) async {
    await state.attachCore();
    var calls = 0;
    setVPN = (_) async { calls++; return true; };
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    for (var i = 0; i < 50; i++) {
      for (final phase in [AppLifecycleState.inactive, AppLifecycleState.hidden,
        AppLifecycleState.paused, AppLifecycleState.hidden, AppLifecycleState.inactive,
        AppLifecycleState.resumed]) {
        binding.handleAppLifecycleStateChanged(phase);
        await tester.pump();
      }
    }
    expect(calls, 0);
  });

  testWidgets('foreign VPN is announced when off arrives before the reply', (tester) async {
    await state.attachCore();
    setVPN = (_) async {
      busy();
      Core.instance.onEmit!('view', view);
      return false;
    };
    state.retake();
    await tester.pump();
    expect(state.toast, contains('系统 VPN 已被占用'));
    expect(state.on, isFalse);
    expect(state.pending, isNull);
    await tester.pump(const Duration(seconds: 40));
  });

  testWidgets('foreign VPN is announced when the reply arrives before off', (tester) async {
    await state.attachCore();
    setVPN = (_) async {
      busy();
      return false;
    };
    state.retake();
    await tester.pump();
    expect(state.toast, contains('系统 VPN 已被占用'));
    Core.instance.onEmit!('view', view);
    expect(state.pending, isNull);
    await tester.pump(const Duration(seconds: 40));
  });

  testWidgets('a superseded failure reply does not announce the old error', (tester) async {
    await state.attachCore();
    final first = Completer<bool>();
    var calls = 0;
    setVPN = (_) => ++calls == 1 ? first.future : Future.value(true);
    state.retake();
    await tester.pump();
    state.toggleTake();
    await tester.pump();
    busy();
    first.complete(false);
    await tester.pump();
    expect(state.toast, isNull);
    view = {'vpn': 'off', 'language': 'zh'};
    Core.instance.onEmit!('view', view);
    await tester.pump(const Duration(seconds: 40));
  });

  testWidgets('a delayed view cannot settle a newer connection request', (tester) async {
    await state.attachCore();
    final oldView = Completer<Object?>();
    readView = () => oldView.future;
    state.retake();
    await tester.pump();
    final newer = Completer<bool>();
    setVPN = (_) => newer.future;
    state.retake();
    await tester.pump();
    busy();
    oldView.complete(view);
    await tester.pump();
    expect(state.toast, isNull);
    expect(state.pending, 'take');
    readView = null;
    view = {'vpn': 'off', 'language': 'zh'};
    newer.complete(false);
    await tester.pump();
    Core.instance.onEmit!('view', view);
    await tester.pump(const Duration(seconds: 40));
  });

  for (final (error, message) in [
    ('vpn_slot_unverified', '无法确认属于 Bowel'),
    ('vpn_state_unknown', '无法确认系统 VPN 状态'),
    ('2203002: VPN exist already', '请先关闭其他 VPN'),
  ]) {
    testWidgets('$error keeps the switch off and announces the reason', (tester) async {
      await state.attachCore();
      setVPN = (_) async {
        view = {'vpn': 'off', 'language': 'zh', 'vpnError': error};
        Core.instance.onEmit!('view', view);
        return false;
      };
      state.retake();
      await tester.pump();
      expect(state.on, isFalse);
      expect(state.pending, isNull);
      expect(state.toast, contains(message));
      await tester.pump(const Duration(seconds: 40));
    });
  }

  testWidgets('host recovery remains connecting beyond the ordinary switch timeout', (tester) async {
    await state.attachCore();
    setVPN = (_) async {
      view = {'vpn': 'connecting', 'language': 'zh', 'vpnError': 'vpn_recovering:VPN 扩展已消失'};
      Core.instance.onEmit!('view', view);
      return false;
    };
    state.retake();
    await tester.pump();
    await tester.pump(const Duration(seconds: 60));
    Core.instance.onEmit!('view', view);
    expect(state.toggle, 'turningOn');
    expect(state.wantOn, isTrue);
    expect(state.toast, isNull);
    view = {'vpn': 'on', 'language': 'zh'};
    Core.instance.onEmit!('view', view);
    expect(state.on, isTrue);
    expect(state.pending, isNull);
    await tester.pump(const Duration(seconds: 4));
    expect(state.exitUnavailable, isTrue);
  });

  testWidgets('map excludes terminal actions and missing exits while retaining real nodes with unknown geography', (tester) async {
    await state.attachCore();
    for (final terminal in ['REJECT', 'REJECT-DROP', 'DIRECT']) {
      view = {'vpn': 'on', 'language': 'zh', 'routes': [
        {'id': 'default', 'name': 'Proxy', 'direct': false, 'auto': true, 'node': 'Unknown real node'},
        {'id': 'block-list', 'name': 'Block list', 'direct': false, 'auto': false, 'node': '', 'terminal': terminal},
        {'id': 'empty', 'name': 'Empty group', 'direct': false, 'auto': true, 'node': ''},
      ]};
      Core.instance.onEmit!('view', view);
      expect(state.routes.map((route) => route.id), contains('block-list'));
      expect(state.route('block-list').terminal, terminal);
      expect(state.route('block-list').hasNode, isFalse);
      expect(state.mapRoutes.map((route) => route.id), ['default']);
    }
    view = {'vpn': 'on', 'routes': [
      {'id': 'default', 'name': 'Proxy', 'direct': false, 'node': 'Unknown real node'},
      {'id': 'block-list', 'name': 'Block list', 'direct': false, 'node': 'New real node'},
    ]};
    Core.instance.onEmit!('view', view);
    expect(state.route('block-list').terminal, isEmpty);
    expect(state.mapRoutes.map((route) => route.id), ['default', 'block-list']);
    view = {'vpn': 'on', 'routes': [
      {'id': 'default', 'name': 'Proxy', 'direct': false, 'node': ''},
    ]};
    Core.instance.onEmit!('view', view);
    expect(state.mapRoutes, isEmpty, reason: 'an old node label cannot produce a phantom map exit');
    push({'vpn': 'off'});
    await tester.pump(const Duration(seconds: 5));
    expect(state.exitUnavailable, isFalse);
  });

  testWidgets('exit times out once across repeated snapshots and recovers without protocol or location', (tester) async {
    view = {'vpn': 'on', 'routes': [_route]};
    await state.attachCore();
    await tester.pumpWidget(_board(state));
    expect(find.text('已连接 · 正在读取出口'), findsOneWidget);
    expect(find.text('未连接'), findsNothing);
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
      push(view);
    }
    await tester.pump(const Duration(milliseconds: 999));
    expect(state.exitUnavailable, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.text('已连接 · 出口信息暂不可用'), findsOneWidget);
    expect(tester.widget<Text>(find.text('已连接 · 出口信息暂不可用')).style!.color, Look.of('paper', false).warnT);
    push(view);
    await tester.pump(const Duration(minutes: 1));
    expect(find.text('已连接 · 出口信息暂不可用'), findsOneWidget);
    expect(methods.where((name) => name == 'view'), hasLength(1));
    expect(switches, isEmpty);
    push({...view, 'exit': {'name': 'test-exit', 'display': 'Synthetic exit'}});
    await tester.pump();
    expect(find.text('Synthetic exit'), findsOneWidget);
    expect(state.missingExit, isFalse);
    expect(data.nodes, isEmpty, reason: 'a remote exit is not a selectable Provider node');
    push({'vpn': 'on', 'routes': [_route]});
    await tester.pump();
    expect(find.text('Synthetic exit'), findsNothing);
    expect(find.text('已连接 · 正在读取出口'), findsOneWidget);
    push({'vpn': 'on', 'nodes': [{'name': 'n', 'display': 'New exit', 'type': 'ss', 'providerName': 'Test'}],
      'routes': [{..._route, 'node': 'n'}]});
    await tester.pump(const Duration(seconds: 5));
    expect(state.exitUnavailable, isFalse);
    expect(find.text('New exit'), findsOneWidget);
    expect(find.textContaining('ss · 来自 Test'), findsOneWidget);
  });

  testWidgets('direct, blocked and closed paths cancel exit timing and a new connection has its own deadline', (tester) async {
    view = {'vpn': 'on', 'routes': [_route]};
    await state.attachCore();
    await tester.pumpWidget(_board(state));
    for (final snapshot in <Map<String, Object?>>[
      {'vpn': 'on', 'mode': 'direct', 'routes': [_route]},
      {'vpn': 'on', 'mode': 'rule', 'routes': [{..._route, 'terminal': 'DIRECT'}]},
      {'vpn': 'on', 'routes': [{..._route, 'terminal': 'REJECT'}]},
      {'vpn': 'on', 'routes': [{..._route, 'terminal': 'REJECT-DROP'}]},
      {'vpn': 'on', 'routes': [{..._route, 'locked': true, 'broken': 'fixed'}]},
      {'vpn': 'off'},
    ]) {
      await tester.pump(const Duration(seconds: 3));
      push(snapshot);
      await tester.pump(const Duration(seconds: 6));
      expect(state.missingExit, isFalse, reason: '$snapshot');
      expect(find.textContaining('正在读取出口'), findsNothing);
      expect(find.textContaining('出口信息暂不可用'), findsNothing);
      push({'vpn': 'on', 'mode': 'rule', 'routes': [_route]});
      await tester.pump();
      expect(find.text('已连接 · 正在读取出口'), findsOneWidget);
    }
    await tester.pump(const Duration(seconds: 4));
    expect(state.exitUnavailable, isTrue);
  });

  for (final (lang, reading, unavailable, checking, reconnecting, targetMissing, normal) in [
    ('zh', '正在读取出口', '出口信息暂不可用', '连接中', '重连中', '未设置探测地址', '正常'),
    ('zh-Hant', '正在讀取出口', '出口資訊暫時無法取得', '連線中', '重新連線中', '未設定探測位址', '正常'),
    ('ja', '出口を確認中', '現在、出口情報を取得できません', '接続中', '再接続中', '確認先が未設定', '正常'),
    ('en', 'Reading exit', 'Exit info unavailable', 'Connecting', 'Reconnecting', 'Probe URL not set', 'OK'),
  ]) {
    testWidgets('$lang health remains on, follows skin and never submits an extra switch', (tester) async {
      view = {'vpn': 'verifying', 'language': lang, 'routes': [_route], 'providers': [_provider]};
      await state.attachCore();
      await tester.pumpWidget(_board(state, skin: 'christmas', dark: true));
      expect(find.text(checking), findsOneWidget);
      expect(find.textContaining(reading), findsOneWidget);
      expect(state.on, isTrue);
      expect(state.wantOn, isTrue);
      expect(state.pending, isNull);
      await tester.pump(const Duration(seconds: 2));
      push({...view, 'vpn': 'target_missing'});
      await tester.pump();
      expect(find.text(targetMissing), findsOneWidget);
      expect(find.text('$targetMissing · $reading'), findsOneWidget);
      expect(tester.widget<Dot>(find.byType(Dot)).color, Look.of('christmas', true).warn);
      expect(state.toggle, 'target_missing');
      expect(state.pending, isNull);
      expect(tester.widget<Toggle>(find.byType(Toggle)).on, isTrue);
      // The bridge reports a heartbeat timeout via the next view.
      push({...view, 'vpn': 'degraded'});
      await tester.pump(const Duration(seconds: 2));
      expect(find.text(reconnecting), findsOneWidget);
      expect(find.textContaining(targetMissing), findsNothing);
      expect(find.textContaining(unavailable), findsOneWidget);
      expect(state.on, isTrue);
      expect(tester.widget<Toggle>(find.byType(Toggle)).on, isTrue);
      expect(state.pending, isNull);
      state.retake();
      importBundle = () async => {'ok': true};
      await state.ask('importBundleFile');
      await tester.pump(const Duration(minutes: 1));
      push({...view, 'vpn': 'target_missing', 'exit': {'name': 'live', 'type': 'vless'}});
      await tester.pump();
      expect(find.text(targetMissing), findsNWidgets(2));
      expect(find.text('live'), findsOneWidget);
      expect(find.text(normal), findsNothing);
      expect(find.textContaining(reconnecting), findsNothing);
      push({...view, 'vpn': 'on'});
      await tester.pump();
      expect(find.textContaining(targetMissing), findsNothing);
      expect(find.text(normal), findsOneWidget);
      expect(find.text('live'), findsOneWidget);
      expect(find.textContaining(unavailable), findsNothing);
      expect(switches, isEmpty);
      expect(methods.where((name) => name == 'tailnetKick'), hasLength(1));
      expect(methods, isNot(contains('probeNetwork')));
      expect(methods, isNot(contains('rebindNetwork')));
      setVPN = accept;
      push({...view, 'vpn': 'degraded'});
      await tester.pump();
      await tester.tap(find.byType(Toggle));
      await tester.pump(const Duration(seconds: 40));
      expect(switches, [false]);
      expect(state.toggle, 'off');
    });
  }

  for (final (takeover, ready, latePush) in [
    ('verifying', true, 'degraded'),
    ('target_missing', false, 'target_missing'),
  ]) {
    testWidgets('$takeover ends a Provider wait and manual shutdown supersedes $latePush', (tester) async {
      view['providers'] = [];
      await state.attachCore();
      state.retake();
      await tester.pump();
      expect(state.waitingProvider, isTrue);
      push({'vpn': takeover, 'providers': [if (ready) _provider]});
      await tester.pumpWidget(_board(state));
      expect(state.waitingProvider, isFalse);
      expect(state.wantOn, isTrue);
      expect(state.toggle, takeover);
      expect(find.text('等待 Provider'), findsNothing);
      expect(tester.widget<Toggle>(find.byType(Toggle)).on, isTrue);
      final closing = Completer<bool>();
      setVPN = (_) => closing.future;
      await tester.tap(find.byType(Toggle));
      await tester.pump();
      push({'vpn': latePush, 'providers': [_provider]});
      expect(state.toggle, 'turningOff');
      expect(state.wantOn, isFalse);
      view['vpn'] = 'off';
      closing.complete(true);
      await tester.pump(const Duration(seconds: 40));
      expect(switches, [false]);
      expect(state.toggle, 'off');
    });
  }

  test('missing physical network has a readable startup error', () {
    expect(Core.message('physical_network_unavailable'), contains('没有可用网络'));
  });

  testWidgets('a successful connection does not announce a failure', (tester) async {
    await state.attachCore();
    setVPN = (_) async {
      view = {'vpn': 'on', 'language': 'zh'};
      Core.instance.onEmit!('view', view);
      return true;
    };
    state.retake();
    await tester.pump();
    expect(state.on, isTrue);
    expect(state.toast, isNull);
    await tester.pump(const Duration(seconds: 40));
  });
}
