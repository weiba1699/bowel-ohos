import 'package:bowel/app/i18n.dart';
import 'package:bowel/app/state.dart';
import 'package:bowel/pages/frame.dart';
import 'package:bowel/pages/sheet.dart';
import 'package:bowel/ui/atoms.dart';
import 'package:bowel/ui/focus.dart';
import 'package:bowel/ui/skin.dart';
import 'package:flutter/material.dart' show Material, MaterialApp;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _host(AppState app, {bool dark = false, double scale = 1}) => MaterialApp(
  home: Material(child: MediaQuery(
    data: MediaQueryData(size: const Size(390, 760), textScaler: TextScaler.linear(scale)),
    child: Skin(
      look: Look.of('paper', dark),
      child: Frame(
        data: const FrameData(top: 0, barInset: 0, nativeBar: false, homeIndicator: 0, form: WindowForm.phone),
        child: ListenableBuilder(listenable: app, builder: (_, _) => SheetHost(app: app)),
      ),
    ),
  )),
);

Finder _row(String title) => find.ancestor(of: find.text(title), matching: find.byType(Tap)).first;
Finder get _checks => find.byWidgetPredicate((w) => w is Ic && w.name == 'check');
Finder get _list => find.byType(CustomScrollView);

void main() {
  late AppState app;

  setUp(() {
    language = 'en';
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTouch;
    app = AppState();
  });

  tearDown(() {
    app.dispose();
    language = 'zh';
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.automatic;
  });

  Future<void> open(WidgetTester tester, {bool dark = false, double scale = 1}) async {
    await tester.binding.setSurfaceSize(const Size(390, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_host(app, dark: dark, scale: scale));
    await tester.pumpAndSettle();
  }

  testWidgets('5000 options build only a viewport and scrolling reaches later rows', (tester) async {
    final built = <int>{};
    var checkedCalls = 0;
    pickSheet<int>(app, 'Large choices', [
      for (var i = 0; i < 5000; i++) PickOption(i, 'Choice $i', leading: Builder(builder: (_) {
        built.add(i);
        return const SizedBox(width: 12, height: 12);
      })),
    ], (_) {}, checked: (_) {
      checkedCalls++;
      return false;
    });
    await open(tester);

    expect(find.text('Choice 0'), findsOneWidget);
    expect(find.descendant(of: _list, matching: find.text('Choice 4999')), findsNothing);
    expect(built.length, lessThan(80));
    expect(checkedCalls, lessThan(160), reason: 'offscreen row widgets must not be created either');
    expect(tester.widget<CustomScrollView>(_list).shrinkWrap, isFalse);
    final scrollable = find.descendant(of: _list, matching: find.byType(Scrollable));
    await tester.scrollUntilVisible(find.text('Choice 120'), 400, scrollable: scrollable, maxScrolls: 40);
    await tester.pumpAndSettle();
    expect(find.text('Choice 120').hitTestable(), findsOneWidget);
    expect(built, contains(120));
    expect(built.length, lessThan(240));
    expect(find.byType(FocusMark).evaluate().length, lessThan(80));
    expect(tester.takeException(), isNull);
  });

  testWidgets('search matches title and subtitle, handles no match and clears after scrolling', (tester) async {
    pickSheet<int>(app, 'Search choices', [
      for (var i = 0; i < 5000; i++) PickOption(i, 'Choice $i', sub: i == 4987 ? 'Special region' : null),
    ], (_) {}, search: true);
    await open(tester);
    final scrollable = find.descendant(of: _list, matching: find.byType(Scrollable));
    await tester.scrollUntilVisible(find.text('Choice 60'), 400, scrollable: scrollable, maxScrolls: 25);

    await tester.enterText(find.byType(EditableText), '  sPeCiAl REGION  ');
    await tester.pumpAndSettle();
    expect(find.text('Choice 4987').hitTestable(), findsOneWidget);
    expect(find.text('Choice 0'), findsNothing);
    expect(tester.widget<CustomScrollView>(_list).shrinkWrap, isTrue);
    expect(tester.getSize(_list).height, lessThan(100));

    await tester.enterText(find.byType(EditableText), 'Choice 4999');
    await tester.pumpAndSettle();
    expect(find.descendant(of: _list, matching: find.text('Choice 4999')).hitTestable(), findsOneWidget);
    await tester.enterText(find.byType(EditableText), 'no matching choice');
    await tester.pumpAndSettle();
    expect(find.byType(FocusMark), findsNothing);
    expect(tester.getSize(_list).height, 0);
    expect(app.sheet, isNotNull);

    await tester.enterText(find.byType(EditableText), '');
    await tester.pumpAndSettle();
    expect(find.text('Choice 0').hitTestable(), findsOneWidget);
    expect(tester.widget<CustomScrollView>(_list).shrinkWrap, isFalse);
    expect(find.byType(FocusMark).evaluate().length, lessThan(80));
    expect(tester.takeException(), isNull);
  });

  testWidgets('short choices fit their content with checked, struck, leading and semantics intact', (tester) async {
    final semantics = tester.ensureSemantics();
    int? picked;
    pickSheet<int>(app, 'Short choices', const [
      PickOption(1, 'First', sub: 'Subtitle', leading: SizedBox(key: ValueKey('leading'), width: 20, height: 20)),
      PickOption(2, 'Second', danger: true),
    ], (v) => picked = v, value: 2, struck: (v) => v == 2);
    await open(tester);

    expect(tester.widget<CustomScrollView>(_list).shrinkWrap, isTrue);
    expect(tester.getSize(_list).height, closeTo(tester.getSize(_row('First')).height + tester.getSize(_row('Second')).height, .1));
    expect(tester.getSize(_list).height, lessThan(150));
    expect(find.byKey(const ValueKey('leading')), findsOneWidget);
    expect(find.text('Subtitle'), findsOneWidget);
    expect(_checks, findsOneWidget);
    expect(tester.widget<Text>(find.text('Second')).style!.decoration, TextDecoration.lineThrough);
    expect(tester.widget<Text>(find.text('Second')).style!.color, Look.of('paper', false).signalT);
    expect(tester.getSemantics(_row('First')), matchesSemantics(label: 'First\nSubtitle', isButton: true, isFocusable: true, hasTapAction: true, hasFocusAction: true));

    await tester.tap(find.text('First'));
    await tester.pumpAndSettle();
    expect(picked, 1);
    expect(app.sheet, isNull);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('keepOpen updates multiple checks and header changes without losing search', (tester) async {
    final selected = <int>{1};
    final picked = <int>[];
    pickSheet<int>(app, 'Multiple choices', [
      for (var i = 0; i < 5000; i++) PickOption(i, 'Choice $i'),
    ], (v) {
      picked.add(v);
      if (!selected.add(v)) selected.remove(v);
    }, search: true, keepOpen: true, checked: selected.contains, struck: (v) => v == 2, header: (refresh) => Btn('Clear picks', onTap: () {
      selected.clear();
      refresh();
    }));
    await open(tester);
    expect(_checks, findsOneWidget);
    final id = app.sheetId;
    await tester.tap(find.text('Choice 2'));
    await tester.pumpAndSettle();
    expect(selected, {1, 2});
    expect(_checks, findsNWidgets(2));
    expect(tester.widget<Text>(find.text('Choice 2')).style!.decoration, TextDecoration.lineThrough);
    expect(app.sheet, isNotNull);
    expect(app.sheetId, id);

    await tester.enterText(find.byType(EditableText), 'Choice 4999');
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: _list, matching: find.text('Choice 4999')));
    await tester.pumpAndSettle();
    expect(selected, {1, 2, 4999});
    expect(picked, [2, 4999]);
    expect(_checks, findsOneWidget);
    await tester.tap(find.text('Clear picks'));
    await tester.pumpAndSettle();
    expect(selected, isEmpty);
    expect(_checks, findsNothing);
    expect(find.descendant(of: _list, matching: find.text('Choice 4999')), findsOneWidget);
    expect(app.sheetId, id);
    expect(app.sheet, isNotNull);
    expect(tester.takeException(), isNull);
  });

  for (final mode in ['value', 'checked', 'struck']) {
    testWidgets('remote initially focuses an offscreen $mode without building the preceding 4500 rows', (tester) async {
      FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
      final built = <int>{};
      final picked = <int>[];
      pickSheet<int>(app, 'Remote choices', [
        for (var i = 0; i < 5000; i++) PickOption(i, 'Choice $i', sub: i.isEven ? 'Two\nlines' : null, leading: Builder(builder: (_) {
          built.add(i);
          return const SizedBox(width: 12, height: 12);
        })),
      ], picked.add, value: mode == 'value' ? 4500 : null, checked: mode == 'checked' ? (v) => v == 4500 : null, struck: mode == 'struck' ? (v) => v == 4500 : null, search: true, keepOpen: true);
      await open(tester);

      expect(find.text('Choice 4500').hitTestable(), findsOneWidget);
      expect(Focus.of(tester.element(find.text('Choice 4500'))).hasPrimaryFocus, isTrue);
      expect(find.text('Choice 0'), findsNothing);
      expect(built.length, lessThan(80));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(picked, [4500]);
      expect(app.sheet, isNotNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(find.text('Choice 4499').hitTestable(), findsOneWidget);
      expect(Focus.of(tester.element(find.text('Choice 4499'))).hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(Focus.of(tester.element(find.text('Choice 4500'))).hasPrimaryFocus, isTrue);
      expect(built.length, lessThan(100));

      await tester.enterText(find.byType(EditableText), 'Choice 4999');
      await tester.pumpAndSettle();
      expect(find.descendant(of: _list, matching: find.text('Choice 4999')).hitTestable(), findsOneWidget);
      await tester.enterText(find.byType(EditableText), '');
      await tester.pumpAndSettle();
      expect(find.text('Choice 0').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('touch opens at the top even when the current choice is far below', (tester) async {
    pickSheet<int>(app, 'Touch choices', [for (var i = 0; i < 5000; i++) PickOption(i, 'Choice $i')], (_) {}, value: 4500);
    await open(tester);
    expect(find.text('Choice 0').hitTestable(), findsOneWidget);
    expect(find.text('Choice 4500'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('variable-height choices retain text scale, theme and bounded layout', (tester) async {
    pickSheet<int>(app, 'Scaled choices', [
      for (var i = 0; i < 5000; i++) PickOption(i, 'Long choice title $i that wraps onto two lines', sub: 'A longer subtitle for a scaled row'),
    ], (_) {}, search: true);
    await open(tester, scale: 1.8);
    expect(find.byType(FocusMark).evaluate().length, lessThan(80));
    expect(tester.getSize(_row('Long choice title 0 that wraps onto two lines')).height, greaterThan(48));
    await tester.pumpWidget(_host(app, dark: true, scale: 1.8));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.text('Long choice title 0 that wraps onto two lines')).style!.color, Look.of('paper', true).ink);
    expect(tester.takeException(), isNull);
  });
}
