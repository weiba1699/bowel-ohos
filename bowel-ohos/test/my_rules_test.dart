import 'package:bowel/app/i18n.dart';
import 'package:bowel/app/state.dart';
import 'package:bowel/pages/frame.dart';
import 'package:bowel/pages/routing.dart';
import 'package:bowel/pages/sheet.dart';
import 'package:bowel/ui/atoms.dart';
import 'package:bowel/ui/skin.dart';
import 'package:flutter/material.dart' show Material, MaterialApp;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _rule(String name, {String kind = 'suffix', bool builtin = false}) => {
  'kind': kind, 'kindName': kind == 'app' ? 'Application' : 'Domain suffix',
  'value': name, 'shown': name, 'builtin': builtin,
};

Map<String, Object?> _service(String id, List<Map> rules, {bool mine = false}) => {
  'id': id, 'name': 'Service $id', 'mine': mine, 'rules': rules,
};

Map<String, Object?> _group(String id, List<Map> services) => {
  'id': id, 'name': 'Group $id', 'services': services,
};

class _TestApp extends AppState {
  final operations = <(String, Map<String, Object?>)>[];
  final edits = <Map<String, Object?>>[];
  int refreshes = 0;

  @override
  Future<void> refreshRouting() async { refreshes++; }

  @override
  Future<bool> routeOp(String op, Map<String, Object?> args) async {
    operations.add((op, args));
    return true;
  }

  @override
  Future<Map?> previewRule(String kind, String text) async => {'kindName': 'Domain suffix', 'value': text};

  @override
  Future<({String? conflict, String? error})> editServiceRule(Map<String, Object?> args) async {
    edits.add(args);
    return (conflict: null, error: null);
  }
}

Widget _host(_TestApp app, {bool dark = false, bool nativeBar = false, double scale = 1}) => MaterialApp(
  home: Material(child: MediaQuery(
    data: MediaQueryData(size: const Size(390, 760), textScaler: TextScaler.linear(scale)),
    child: Skin(
      look: Look.of('paper', dark),
      child: Frame(
        data: FrameData(top: 0, barInset: nativeBar ? 48 : 0, nativeBar: nativeBar, homeIndicator: 0, form: WindowForm.phone),
        child: Stack(fit: StackFit.expand, children: [
          Navigator(
            key: app.settingsNav,
            onGenerateRoute: (_) => PageRouteBuilder<void>(pageBuilder: (_, _, _) => Builder(
              builder: (context) => Center(child: Btn('Open rules', onTap: () => pushPage(context, MyRulesPage(app: app)))),
            )),
          ),
          ListenableBuilder(listenable: app, builder: (_, _) => SheetHost(app: app)),
        ]),
      ),
    ),
  )),
);

Finder _action(String label) => find.byWidgetPredicate((w) => w is Tap && w.label == label);
Finder get _list => find.descendant(of: find.byType(MyRulesPage), matching: find.byType(ListView));
Finder get _back => find.byWidgetPredicate((w) => w is IconBox && w.label == 'Back');

void main() {
  late _TestApp app;

  setUp(() {
    language = 'en';
    app = _TestApp()..routing = {
      'groups': <Map>[],
      'kinds': [{'id': 'suffix', 'name': 'Domain suffix'}],
    };
  });

  tearDown(() {
    app.dispose();
    language = 'zh';
  });

  Future<void> open(WidgetTester tester, {bool dark = false, bool nativeBar = false, double scale = 1}) async {
    await tester.binding.setSurfaceSize(const Size(390, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_host(app, dark: dark, nativeBar: nativeBar, scale: scale));
    await tester.tap(find.text('Open rules'));
    await tester.pumpAndSettle();
  }

  testWidgets('5000 rules create only visible rows and a later rule can be edited', (tester) async {
    app.routing!['groups'] = [
      _group('ai', [_service('work', [for (var i = 0; i < 5000; i++) _rule('rule-$i.example')])]),
    ];
    await open(tester);
    expect(app.refreshes, 1);
    expect(find.text('rule-0.example'), findsOneWidget);
    expect(find.text('rule-4999.example'), findsNothing);
    expect(_action('Delete rule').evaluate().length, lessThan(60));
    expect(_action('Edit rule').evaluate().length, lessThan(60));

    final scrollable = find.descendant(of: _list, matching: find.byType(Scrollable));
    await tester.scrollUntilVisible(find.text('rule-120.example'), 400, scrollable: scrollable, maxScrolls: 50);
    await tester.pumpAndSettle();
    expect(find.text('rule-120.example').hitTestable(), findsOneWidget);
    expect(_action('Delete rule').evaluate().length, lessThan(60));
    await tester.tap(find.text('rule-120.example'));
    await tester.pumpAndSettle();
    expect(app.sheet, isNotNull);
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'rule-120.example');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(app.edits.single['old'], {'kind': 'suffix', 'value': 'rule-120.example', 'route': 'ai', 'service': 'work'});
    expect(app.edits.single['route'], 'ai');
    expect(app.edits.single['text'], 'rule-120.example');
    expect(app.sheet, isNull);
    expect(find.text('rule-120.example').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('group and service order, builtin filter and skip-VPN explanation stay intact', (tester) async {
    app.vpnExcluded = 'com.example.skipped';
    app.routing!['groups'] = [
      _group('ai', [
        _service('mine:ai', [_rule('first.example'), _rule('hidden.example', builtin: true), _rule('com.example.skipped', kind: 'app')], mine: true),
        _service('work', [_rule('second.example')]),
      ]),
      _group('direct', [_service('mine:direct', [_rule('third.example')], mine: true)]),
    ];
    await open(tester);
    expect(find.text('hidden.example'), findsNothing);
    expect(_action('Delete rule'), findsNWidgets(4));
    expect(_action('Edit rule'), findsNWidgets(3), reason: 'unsupported application rules still only allow deletion');
    expect(find.text('Domain suffix · Group ai'), findsOneWidget);
    expect(find.text('Domain suffix · Group ai · Service work'), findsOneWidget);
    expect(find.text('Domain suffix · Group direct'), findsOneWidget);
    expect(find.text('Application · Group ai · Set to skip Bowel; rule stops matching after a reconnect'), findsOneWidget);
    expect(tester.getTopLeft(find.text('first.example')).dy, lessThan(tester.getTopLeft(find.text('second.example')).dy));
    expect(tester.getTopLeft(find.text('second.example')).dy, lessThan(tester.getTopLeft(find.text('third.example')).dy));
    await tester.tap(find.text('com.example.skipped'));
    await tester.pumpAndSettle();
    expect(app.sheet, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('deletion still confirms and targets the selected rule after scrolling', (tester) async {
    app.routing!['groups'] = [
      _group('media', [_service('mine:media', [for (var i = 0; i < 5000; i++) _rule('rule-$i.example')], mine: true)]),
    ];
    await open(tester);
    final scrollable = find.descendant(of: _list, matching: find.byType(Scrollable));
    await tester.scrollUntilVisible(find.text('rule-100.example'), 400, scrollable: scrollable, maxScrolls: 45);
    await tester.pumpAndSettle();
    final row = find.ancestor(of: find.text('rule-100.example'), matching: find.byType(Row)).first;
    await tester.tap(find.descendant(of: row, matching: _action('Delete rule')));
    await tester.pumpAndSettle();
    expect(find.text('Delete this rule'), findsOneWidget);
    expect(app.operations, isEmpty);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.operations, isEmpty);
    expect(app.sheet, isNull);
    await tester.tap(find.descendant(of: row, matching: _action('Delete rule')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(app.operations, hasLength(1));
    expect(app.operations.single.$1, 'removeRule');
    expect(app.operations.single.$2, {'kind': 'suffix', 'text': 'rule-100.example', 'route': 'media'});
    expect(app.sheet, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('routing refresh updates rows and an empty result preserves explanation and back navigation', (tester) async {
    app.routing!['groups'] = [_group('ai', [_service('work', [_rule('old.example')])])];
    await open(tester);
    app.set(() => app.routing!['groups'] = [_group('direct', [_service('mine:direct', [_rule('new.example')], mine: true)])]);
    await tester.pumpAndSettle();
    expect(find.text('old.example'), findsNothing);
    expect(find.text('new.example'), findsOneWidget);
    expect(find.text('Domain suffix · Group direct'), findsOneWidget);
    app.set(() => app.routing!['groups'] = [_group('direct', [_service('builtins', [_rule('builtin.example', builtin: true)])])]);
    await tester.pumpAndSettle();
    expect(find.text('No rules yet. Open a connection in Activity to send it through a chosen route.'), findsOneWidget);
    expect(_action('Delete rule'), findsNothing);
    expect(app.settingsNav.currentState!.canPop(), isTrue);
    expect(Navigator.of(tester.element(find.text('My rules')), rootNavigator: true).canPop(), isFalse);
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(find.text('Open rules'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final nativeBar in [false, true]) {
    testWidgets('long rules keep theme, variable row height and ${nativeBar ? 'native' : 'Flutter'} navigation dock', (tester) async {
      app.routing!['groups'] = [_group('ai', [_service('work', [for (var i = 0; i < 5000; i++) _rule('long-rule-$i.with-several-parts.example')])])];
      await open(tester, nativeBar: nativeBar, scale: 1.6);
      expect(_action('Delete rule').evaluate().length, lessThan(60));
      expect(_back.hitTestable(), findsOneWidget);
      await tester.pumpWidget(_host(app, dark: true, nativeBar: nativeBar, scale: 1.6));
      await tester.pumpAndSettle();
      final first = find.text('long-rule-0.with-several-parts.example');
      expect(tester.widget<Text>(first).style!.color, Look.of('paper', true).ink);
      expect(_action('Delete rule').evaluate().length, lessThan(60));
      expect(_back.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
