import 'package:bowel/app/state.dart';
import 'package:bowel/pages/activity.dart';
import 'package:bowel/pages/frame.dart';
import 'package:bowel/ui/skin.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestApp extends AppState {
  @override
  Future<void> takeLink() async {}
}

const _frame = FrameData(
  top: 0,
  barInset: 47,
  nativeBar: false,
  homeIndicator: 0,
  form: WindowForm.phone,
  systemBottom: 24,
);

Widget _host(_TestApp app, Look look, {double keyboard = 0}) => MaterialApp(
  home: MediaQuery(
    data: MediaQueryData(size: const Size(390, 844), disableAnimations: true, viewInsets: EdgeInsets.only(bottom: keyboard)),
    child: Skin(
      look: look,
      child: Frame(
        data: _frame,
        child: Material(
          color: look.paper,
          child: ListenableBuilder(listenable: app, builder: (_, _) => ActivityPage(app: app)),
        ),
      ),
    ),
  ),
);

LinearGradient _dockGradient(WidgetTester tester) {
  for (final box in tester.widgetList<DecoratedBox>(find.descendant(of: find.byType(ListPage), matching: find.byType(DecoratedBox)))) {
    final decoration = box.decoration;
    if (decoration is BoxDecoration && decoration.gradient is LinearGradient) {
      return decoration.gradient! as LinearGradient;
    }
  }
  fail('ListPage has no dock gradient');
}

Color _colorAt(LinearGradient gradient, double t) {
  final stops = gradient.stops!;
  if (t <= stops.first) return gradient.colors.first;
  for (var i = 1; i < stops.length; i++) {
    if (t <= stops[i]) {
      final f = (t - stops[i - 1]) / (stops[i] - stops[i - 1]);
      return Color.lerp(gradient.colors[i - 1], gradient.colors[i], f)!;
    }
  }
  return gradient.colors.last;
}

void _expectPaper(Color color, Look look) {
  expect(color.a, 1.0);
  int channel(double v) => (v * 255).round();
  expect((channel(color.r), channel(color.g), channel(color.b)), (channel(look.paper.r), channel(look.paper.g), channel(look.paper.b)));
}

void main() {
  testWidgets('activity dock has an opaque paper backdrop in light, dark and keyboard layouts', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final app = _TestApp();
    addTearDown(app.dispose);

    for (final dark in [false, true]) {
      final look = Look.of('paper', dark);
      for (final keyboard in [0.0, 300.0]) {
        await tester.pumpWidget(_host(app, look, keyboard: keyboard));
        await tester.pump();
        expect(tester.takeException(), isNull);
        final gradient = _dockGradient(tester);
        final dockBottom = keyboard > _frame.barInset ? keyboard + 6 : _frame.barReserve;
        final fadeH = dockBottom + 84 + 20;
        expect(_colorAt(gradient, 0).a, 0);
        _expectPaper(_colorAt(gradient, (14 + 18) / fadeH), look);
        _expectPaper(_colorAt(gradient, (14 + 36 + 4 + 22) / fadeH), look);
        expect(_colorAt(gradient, 1).a, lessThan(1));
      }
    }
  });

  testWidgets('activity chips still switch between logs and connection filters', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final app = _TestApp();
    addTearDown(app.dispose);
    await tester.pumpWidget(_host(app, Look.of('paper', false)));
    await tester.pump();

    expect(find.text('全部'), findsOneWidget);
    await tester.tap(find.text('日志'));
    await tester.pump();
    expect(app.showLog, isTrue);
    expect(find.text('警告'), findsOneWidget);
    _expectPaper(_colorAt(_dockGradient(tester), 0.1), Look.of('paper', false));
    await tester.tap(find.text('警告'));
    await tester.pump();
    expect(app.logFilter, 'warn');
  });
}
