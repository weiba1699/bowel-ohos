import 'package:bowel/ui/atoms.dart';
import 'package:bowel/ui/skin.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _surface(Widget child, {bool dark = false}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Skin(
        look: Look.of('paper', dark),
        child: Align(alignment: Alignment.topCenter, child: SizedBox(width: 240, child: child)),
      ),
    );

class _Probe extends StatefulWidget {
  const _Probe({required this.onMount, required this.onDispose});

  final VoidCallback onMount, onDispose;

  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox(height: 120);
}

void main() {
  testWidgets('closed content stays unbuilt across parent rebuilds', (tester) async {
    var builds = 0;
    Widget content(BuildContext context) {
      builds++;
      return const SizedBox(height: 120);
    }

    await tester.pumpWidget(_surface(Accordion(open: false, builder: content)));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpWidget(_surface(Accordion(open: false, builder: content), dark: true));
    expect(builds, 0);
    expect(tester.getSize(find.byType(Accordion)).height, 0);
  });

  testWidgets('opening animates height without rebuilding its content each frame', (tester) async {
    var builds = 0;
    Widget content(BuildContext context) {
      builds++;
      return const SizedBox(height: 120);
    }

    await tester.pumpWidget(_surface(Accordion(open: false, builder: content)));
    await tester.pumpWidget(_surface(Accordion(open: true, builder: content)));
    expect(builds, 1);
    await tester.pump(const Duration(milliseconds: 80));
    final partialHeight = tester.getSize(find.byType(Accordion)).height;
    expect(partialHeight, greaterThan(0));
    expect(partialHeight, lessThan(120));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 200));
    expect(builds, 1);
    expect(tester.getSize(find.byType(Accordion)).height, 120);
  });

  testWidgets('parent data refreshes during and after the opening animation', (tester) async {
    var builds = 0;
    Widget page(bool open, String value) => _surface(Accordion(
          open: open,
          builder: (context) {
            builds++;
            return SizedBox(height: 120, child: Text(value));
          },
        ));

    await tester.pumpWidget(page(false, 'old'));
    await tester.pumpWidget(page(true, 'old'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpWidget(page(true, 'new'));
    expect(find.text('new'), findsOneWidget);
    expect(find.text('old'), findsNothing);
    expect(builds, 2);
    await tester.pump(const Duration(milliseconds: 400));
    expect(builds, 2);
    await tester.pumpWidget(page(true, 'latest'));
    expect(find.text('latest'), findsOneWidget);
    expect(builds, 3);
  });

  testWidgets('content keeps inherited skin updates when the Accordion is unchanged', (tester) async {
    var builds = 0;
    final accordion = Accordion(
      open: true,
      builder: (context) {
        builds++;
        final look = Skin.of(context);
        return Text(look.isDark ? 'dark' : 'light', style: TextStyle(color: look.ink));
      },
    );

    await tester.pumpWidget(_surface(accordion));
    expect(find.text('light'), findsOneWidget);
    expect(builds, 1);
    await tester.pumpWidget(_surface(accordion, dark: true));
    expect(find.text('dark'), findsOneWidget);
    expect(builds, 2);
    expect(tester.widget<Text>(find.text('dark')).style!.color, Look.of('paper', true).ink);
  });

  testWidgets('collapse disposes content only when dismissed and reopening mounts it again', (tester) async {
    var builds = 0, mounts = 0, disposals = 0;
    Widget content(BuildContext context) {
      builds++;
      return _Probe(onMount: () => mounts++, onDispose: () => disposals++);
    }

    await tester.pumpWidget(_surface(Accordion(open: true, builder: content)));
    expect(mounts, 1);
    await tester.pumpWidget(_surface(Accordion(open: false, builder: content)));
    expect(builds, 2);
    await tester.pump(const Duration(milliseconds: 140));
    expect(find.byType(_Probe), findsOneWidget);
    expect(disposals, 0);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(_Probe), findsNothing);
    expect(disposals, 1);
    expect(builds, 2);
    await tester.pumpWidget(_surface(Accordion(open: false, builder: content)));
    expect(builds, 2);
    await tester.pumpWidget(_surface(Accordion(open: true, builder: content)));
    expect(builds, 3);
    expect(mounts, 2);
    expect(disposals, 1);
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets('reversing before collapse finishes retains mounted state and the latest data', (tester) async {
    var builds = 0, mounts = 0, disposals = 0;
    Widget page(bool open, String value) => _surface(Accordion(
          open: open,
          builder: (context) {
            builds++;
            return Column(mainAxisSize: MainAxisSize.min, children: [
              Text(value),
              _Probe(onMount: () => mounts++, onDispose: () => disposals++),
            ]);
          },
        ));

    await tester.pumpWidget(page(false, 'initial'));
    await tester.pumpWidget(page(true, 'opening'));
    await tester.pump(const Duration(milliseconds: 100));
    final mounted = tester.state(find.byType(_Probe));
    await tester.pumpWidget(page(false, 'closing'));
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pumpWidget(page(true, 'reopened'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('reopened'), findsOneWidget);
    expect(tester.state(find.byType(_Probe)), same(mounted));
    expect(builds, 3);
    expect(mounts, 1);
    expect(disposals, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(disposals, 1);
  });
}
