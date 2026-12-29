import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bowel/app/i18n.dart';
import 'package:bowel/main.dart' show watchUiCaches;
import 'package:bowel/skin/images.dart';
import 'package:bowel/skin/paint.dart';
import 'package:bowel/skin/pack.dart';
import 'package:bowel/skin/registry.dart';
import 'package:bowel/skin/view.dart';
import 'package:bowel/ui/skin.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show SystemChannels, rootBundle;
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart' show svg;
import 'package:flutter_test/flutter_test.dart';

const _ids = <String>{
  'paper', 'broadsheet', 'phosphor', 'neon', 'blueprint', 'sakura',
  'shanshui', 'celadon', 'dunhuang', 'dusk', 'aurora', 'obsidian',
  'riso', 'mrrobot', 'machine', 'samaritan', 'christmas',
};

Widget _surface(String id, {bool dark = false, bool still = true, bool reduced = false, Widget? child}) =>
    MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Skin(
          look: Look.of(id, dark),
          child: SkinMotion(
            still: still,
            child: ColoredBox(
              color: Look.of(id, dark).paper,
              child: Stack(fit: StackFit.expand, children: [
                const SkinSurface(name: 'window', insets: EdgeInsets.only(top: 24, bottom: 16), tabBar: true),
                ?child,
              ]),
            ),
          ),
        ),
      ),
    );

Widget _resourceSurface({String id = 'blueprint', String name = 'window', bool dark = false, bool enabled = true, bool still = false, bool reduced = false}) =>
    MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Skin(
          look: Look.of(id, dark),
          child: SkinMotion(
            still: still,
            child: TickerMode(enabled: enabled, child: SkinSurface(name: name)),
          ),
        ),
      ),
    );

CustomPainter _surfacePainter(WidgetTester tester) => tester.widget<CustomPaint>(find.byType(CustomPaint).first).painter!;

/// Captures only pictures the painter records, without framework layer recordings.
List<ui.Picture> _paintPictures(CustomPainter painter, Size size) {
  final created = <ui.Picture>[];
  final previous = ui.Picture.onCreate;
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  try {
    ui.Picture.onCreate = (picture) {
      created.add(picture);
      previous?.call(picture);
    };
    painter.paint(canvas, size);
  } finally {
    ui.Picture.onCreate = previous;
    recorder.endRecording().dispose();
  }
  return created;
}

List<Object?> _watchCaches(WidgetTester tester) {
  final binding = tester.binding;
  binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  final oldImages = (imageCache.maximumSize, imageCache.maximumSizeBytes);
  final oldSvg = (svg.cache.maximumSize, svg.cache.maximumByteSize);
  final budgets = <Object?>[];
  binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.skia, (call) async {
    if (call.method == 'Skia.setResourceCacheMaxBytes') budgets.add(call.arguments);
    return false; // No backend budget to rely on.
  });
  SkinImages.instance.setSuspended(true);
  final listener = watchUiCaches();
  addTearDown(() {
    listener.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.skia, null);
    SkinImages.instance.setSuspended(true);
    SkinImages.instance.setSuspended(false);
    imageCache
      ..maximumSize = oldImages.$1
      ..maximumSizeBytes = oldImages.$2;
    svg.cache
      ..clear()
      ..maximumSize = oldSvg.$1
      ..maximumByteSize = oldSvg.$2;
  });
  return budgets;
}

Future<SkinImage> _loadImage(SkinPack pack, String src) async {
  final images = SkinImages.instance;
  final loaded = Completer<SkinImage>();
  void arrived() {
    final image = images.get(pack, src);
    if (image != null && !loaded.isCompleted) loaded.complete(image);
  }
  images.addListener(arrived);
  try {
    arrived();
    return await loaded.future.timeout(const Duration(seconds: 5));
  } finally {
    images.removeListener(arrived);
  }
}

void main() {
  tearDown(() => language = 'zh');

  test('all seventeen bundled skins load with palettes and four names', () {
    final registry = SkinRegistry.instance;
    expect(registry.errors, isEmpty);
    expect(registry.ids.toSet(), _ids);
    expect(registry.ids.first, 'paper');
    for (final id in registry.ids) {
      final pack = registry.of(id);
      expect(pack.id, id);
      for (final lang in languages) {
        expect(pack.name(lang), isNotEmpty, reason: '$id/$lang');
        language = lang;
        expect(skinName(id), pack.name(lang));
      }
      for (final dark in [false, true]) {
        final look = Look.of(id, dark);
        expect(look.id, id);
        expect(look.isDark, pack.isDark(dark));
        expect(look.routes, hasLength(5));
        expect(contrast(look.mute, look.sheet), greaterThanOrEqualTo(4.5), reason: '$id/$dark');
        expect(Look.of(id, dark, custom: 'ink').accent, look.ink);
      }
    }
    expect(Look.of('missing-skin', false).id, 'paper');
    expect(Look.of('aurora', false).isDark, isTrue);
    expect(Look.of('blueprint', false).isDark, isFalse);
    expect(Look.of('blueprint', true).isDark, isTrue);
  });

  test('HarmonyOS preserves monospace and serif font families', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(Look.of('machine', true).font, 'monospace');
    expect(Look.of('samaritan', true).font, 'monospace');
    expect(Look.of('mrrobot', true).font, 'monospace');
    expect(Look.of('shanshui', false).disp, 'serif');
  });

  test('narrow and short surfaces select the appropriate drawing branches', () {
    SkinScene scene(double width, double height) => SkinScene(
      pack: SkinRegistry.instance.of('machine'), dark: true,
      area: Rect.fromLTWH(0, 0, width, height),
    );
    expect(whenHolds({'maxWidth': 400}, scene(360, 800)), isTrue);
    expect(whenHolds({'maxWidth': 400}, scene(600, 800)), isFalse);
    expect(whenHolds({'minWidth': 400}, scene(360, 800)), isFalse);
    expect(whenHolds({'minHeight': 160}, scene(600, 80)), isFalse);
    expect(whenHolds({'minHeight': 160}, scene(600, 800)), isTrue);
    expect(whenHolds({'maxWidth': 400}, scene(400, 800)), isFalse);
  });

  testWidgets('each bundled skin paints on phone and landscape in both appearances', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final size in [const Size(360, 800), const Size(1024, 600)]) {
      await tester.binding.setSurfaceSize(size);
      for (final id in SkinRegistry.instance.ids) {
        for (final dark in [false, true]) {
          await tester.pumpWidget(_surface(id, dark: dark));
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '$id/$dark/$size');
        }
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('aurora keeps its curtains on the first resumed frame before the asset returns', (tester) async {
    _watchCaches(tester);
    final pack = SkinRegistry.instance.of('aurora');
    final first = (await tester.runAsync(() => _loadImage(pack, 'curtains.png')))!;
    expect(first.size, const Size(1200, 504));
    final key = GlobalKey();
    await tester.pumpWidget(RepaintBoundary(key: key, child: _surface('aurora')));
    Future<Uint8List> pixels() async {
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: .5);
      try {
        return (await image.toByteData())!.buffer.asUint8List();
      } finally {
        image.dispose();
      }
    }

    final before = (await tester.runAsync(pixels))!;
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.paused);
    final messenger = tester.binding.defaultBinaryMessenger;
    final reply = Completer<ByteData?>();
    var requests = 0;
    messenger.allMessagesHandler = (channel, handler, message) {
      if (channel != 'flutter/assets') return handler?.call(message);
      requests++;
      return reply.future;
    };
    addTearDown(() => messenger.allMessagesHandler = null);
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.resumed);
    await tester.pump();
    final restored = (await tester.runAsync(pixels))!;
    expect(listEquals(before, restored), isTrue, reason: 'The first visible frame must still include the curtains');
    expect(requests, 1);
    // Pause again while the previous read has not finished.
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.paused);
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.resumed);
    await tester.pump();
    expect(listEquals(before, (await tester.runAsync(pixels))!), isTrue);
    expect(requests, 2);
    messenger.allMessagesHandler = null;
    reply.complete(await rootBundle.load(builtinAsset('aurora', 'curtains.png')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Christmas draws controls and map from the same pack', (tester) async {
    final look = Look.of('christmas', true);
    expect(Adorn.has(look, 'primary-button'), isTrue);
    expect(Adorn.has(Look.of('paper', false), 'primary-button'), isFalse);
    await tester.pumpWidget(_surface('christmas', dark: true, child: Column(children: [
      const SizedBox(height: 100),
      SizedBox(width: 180, height: 48, child: Adorn(
        target: 'primary-button', radius: 12, seed: seedOf('Connect'), fill: look.accent,
        child: Center(child: Text('Connect', style: look.text(16, color: look.onAccent))),
      )),
      const Expanded(child: SkinSurface(name: 'map')),
      const SizedBox(height: 48, child: Adorn(target: 'tab-bar', radius: 0, seed: 7, child: SizedBox.expand())),
    ])));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('skin frames stop for background, still mode and reduced motion', (tester) async {
    await tester.pumpWidget(_surface('christmas', still: false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await tester.pumpWidget(_surface('christmas', still: true));
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(_surface('christmas', still: false, reduced: true));
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('switching from animated to static skin stops its old frame clock', (tester) async {
    await tester.pumpWidget(_surface('christmas', still: false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await tester.pumpWidget(_surface('blueprint', still: false));
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(_surface('christmas', still: false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('skin card previews stay still even when window motion is on', (tester) async {
    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(),
      child: Directionality(textDirection: TextDirection.ltr,
        child: Skin(look: Look.of('christmas', true), child: const SkinMotion(
          still: false, child: SkinSurface(name: 'card'),
        )),
      ),
    ));
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('hidden skin twinkle stops and resumes with TickerMode', (tester) async {
    await tester.pumpWidget(_resourceSurface(id: 'christmas', name: 'map'));
    final painter = tester.widgetList<CustomPaint>(find.byType(CustomPaint)).last.painter!;
    var repaints = 0;
    void changed() => repaints++;
    painter.addListener(changed);
    addTearDown(() => painter.removeListener(changed));

    await tester.pump(const Duration(milliseconds: 950));
    expect(repaints, greaterThan(0));
    await tester.pumpWidget(_resourceSurface(id: 'christmas', name: 'map', enabled: false));
    var before = repaints;
    await tester.pump(const Duration(seconds: 3));
    expect(repaints, before);
    expect(tester.binding.transientCallbackCount, 0);

    await tester.pumpWidget(_resourceSurface(id: 'christmas', name: 'map'));
    before = repaints;
    await tester.pump(const Duration(milliseconds: 950));
    expect(repaints, greaterThan(before));
    for (final surface in [
      _resourceSurface(id: 'christmas', name: 'map', still: true),
      _resourceSurface(id: 'christmas', name: 'map', reduced: true),
      _resourceSurface(id: 'blueprint', name: 'map'),
    ]) {
      await tester.pumpWidget(surface);
      before = repaints;
      await tester.pump(const Duration(seconds: 3));
      expect(repaints, before);
    }
    await tester.pumpWidget(_resourceSurface(id: 'christmas', name: 'map'));
    before = repaints;
    await tester.pump(const Duration(milliseconds: 950));
    expect(repaints, greaterThan(before));
    painter.removeListener(changed);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('static recordings survive rebuilds and release on invalidation and unmount', (tester) async {
    await tester.pumpWidget(_resourceSurface());
    const firstSize = Size(301, 199), nextSize = Size(319, 211);
    final first = _paintPictures(_surfacePainter(tester), firstSize).single;
    expect(first.debugDisposed, isFalse);

    await tester.pumpWidget(_resourceSurface());
    // Force a paint even if the boundary has retained its pixels.
    final rebuilt = _surfacePainter(tester);
    expect(_paintPictures(rebuilt, firstSize), isEmpty);
    expect(first.debugDisposed, isFalse);
    final resized = _paintPictures(rebuilt, nextSize).single;
    expect(first.debugDisposed, isTrue);
    expect(resized.debugDisposed, isFalse);

    await tester.pumpWidget(_resourceSurface(dark: true));
    expect(resized.debugDisposed, isTrue);
    final dark = _paintPictures(_surfacePainter(tester), firstSize).single;
    await tester.pumpWidget(_resourceSurface(id: 'shanshui'));
    expect(dark.debugDisposed, isTrue);
    final changed = _paintPictures(_surfacePainter(tester), firstSize).single;
    await tester.pumpWidget(const SizedBox.shrink());
    expect(changed.debugDisposed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('background trims UI caches without another frame and resume restores still skins', (tester) async {
    const mib = 1024 * 1024;
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    final budgets = _watchCaches(tester);

    final image = (await tester.runAsync(() => createTestImage(cache: false)))!;
    imageCache.putIfAbsent('sample', () => OneFrameImageStreamCompleter(SynchronousFuture(ImageInfo(image: image))));
    await svg.cache.putIfAbsent('sample', () async => ByteData(8));
    await tester.pumpWidget(_resourceSurface(still: true));
    const size = Size(301, 199);
    final first = _paintPictures(_surfacePainter(tester), size).single;
    lifecycle(AppLifecycleState.inactive);
    expect(first.debugDisposed, isFalse);
    expect(imageCache.currentSize, greaterThan(0));
    expect(svg.cache.currentByteSize, greaterThan(0));
    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.paused);
    expect(first.debugDisposed, isTrue);
    expect(imageCache.currentSize, 0);
    expect(imageCache.maximumSizeBytes, 0);
    expect(svg.cache.currentByteSize, 0);
    expect(svg.cache.maximumByteSize, 0);
    expect(SkinImages.instance.suspended, isTrue);
    expect(_paintPictures(_surfacePainter(tester), size), isEmpty);

    lifecycle(AppLifecycleState.hidden);
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.resumed);
    await tester.pump();
    expect((imageCache.maximumSize, imageCache.maximumSizeBytes), (64, 16 * mib));
    expect((svg.cache.maximumSize, svg.cache.maximumByteSize), (64, 4 * mib));
    expect(budgets, [24 * mib, 2 * mib, 24 * mib]);
    expect(SkinImages.instance.suspended, isFalse);
    final restored = _paintPictures(_surfacePainter(tester), size).single;
    await tester.pumpWidget(const SizedBox.shrink());
    expect(restored.debugDisposed, isTrue);
  });

  testWidgets('memory pressure frees custom caches without suspending the foreground', (tester) async {
    _watchCaches(tester);
    final pack = SkinRegistry.instance.of('aurora');
    final images = SkinImages.instance;
    final first = (await tester.runAsync(() => _loadImage(pack, 'curtains.png')))!;
    await tester.pumpWidget(_resourceSurface(still: true));
    const size = Size(301, 199);
    final painter = _surfacePainter(tester);
    final picture = _paintPictures(painter, size).single;
    const d = 'M0 0L1 1Z';
    final path = svgPath(d);
    await svg.cache.putIfAbsent('loaded', () async => ByteData(8));
    final pending = Completer<ByteData>();
    final lateSvg = svg.cache.putIfAbsent('late', () => pending.future);
    tester.binding.handleMemoryPressure();
    expect(picture.debugDisposed, isTrue);
    expect(svgPath(d), isNot(same(path)));
    expect(svg.cache.currentByteSize, 0);
    pending.complete(ByteData(4));
    await lateSvg;
    expect(svg.cache.count, 0);
    expect(images.suspended, isFalse);
    expect(imageCache.maximumSize, 64);
    expect(svg.cache.maximumSize, 64);
    final restored = await tester.runAsync(() => _loadImage(pack, 'curtains.png'));
    expect(restored, isNot(same(first)));
    expect(restored?.size, first.size);
    expect(_paintPictures(painter, size), hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('late skin asset cannot start a decode after suspension or replace a fresh request', (tester) async {
    _watchCaches(tester);
    final pack = SkinRegistry.instance.of('aurora');
    final images = SkinImages.instance;
    final messenger = tester.binding.defaultBinaryMessenger;
    final replies = <Completer<ByteData?>>[];
    messenger.allMessagesHandler = (channel, handler, message) {
      if (channel != 'flutter/assets') return handler?.call(message);
      replies.add(Completer<ByteData?>());
      return replies.last.future;
    };
    addTearDown(() => messenger.allMessagesHandler = null);
    const src = 'late.svg';
    final bytes = ByteData.sublistView(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>'));
    final before = images.loaded;
    expect(images.get(pack, src), isNull);
    images.setSuspended(true);
    expect(images.get(pack, src), isNull);
    expect(replies, hasLength(1));
    images.setSuspended(false);
    expect(images.get(pack, src), isNull);
    expect(replies, hasLength(2));
    replies.first.complete(bytes);
    await tester.pump();
    expect(svg.cache.count, 0);
    expect(images.loaded, before);
    expect(images.get(pack, src), isNull);
    expect(replies, hasLength(2));
    images.setSuspended(true);
    replies.last.complete(bytes);
    await tester.pump();
    expect(svg.cache.count, 0);
    expect(images.loaded, before);
  });

  testWidgets('skin rasters scale to the 8 MiB budget and evict older pixels', (tester) async {
    _watchCaches(tester);
    final pack = SkinRegistry.instance.of('aurora');
    final directory = (await tester.runAsync(() => Directory.systemTemp.createTemp('bowel-raster-limit-')))!;
    addTearDown(() async => directory.delete(recursive: true));
    final local = SkinPack.parse(jsonEncode(pack.json), dir: directory.path);
    await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(const Color(0xff114466), BlendMode.src);
      final picture = recorder.endRecording();
      final bitmap = await picture.toImage(3072, 1536);
      final data = await bitmap.toByteData(format: ui.ImageByteFormat.png);
      await File('${directory.path}/large.png').writeAsBytes(Uint8List.sublistView(data!));
      bitmap.dispose();
      picture.dispose();
      final small = await _loadImage(pack, 'curtains.png');
      final scaled = await _loadImage(local, 'large.png');
      expect(scaled.size, const Size(2048, 1024));
      expect(SkinImages.instance.get(local, 'large.png'), same(scaled));
      expect(await _loadImage(pack, 'curtains.png'), isNot(same(small)));
    });
  });

  testWidgets('skin reads are bounded and a low memory warning drops the suspended preview', (tester) async {
    _watchCaches(tester);
    final pack = SkinRegistry.instance.of('aurora');
    await tester.runAsync(() => _loadImage(pack, 'curtains.png'));
    final images = SkinImages.instance;
    images.setSuspended(true);
    tester.binding.handleMemoryPressure();
    expect(images.suspended, isTrue);
    images.setSuspended(false);
    final messenger = tester.binding.defaultBinaryMessenger;
    final waiting = <Completer<ByteData?>>[];
    messenger.allMessagesHandler = (channel, handler, message) {
      if (channel != 'flutter/assets') return handler?.call(message);
      waiting.add(Completer<ByteData?>());
      return waiting.last.future;
    };
    addTearDown(() => messenger.allMessagesHandler = null);
    expect(images.get(pack, 'curtains.png'), isNull);
    for (var i = 0; i < 20; i++) {
      images.get(pack, 'busy-$i.png');
    }
    expect(waiting, hasLength(2));
    images.setSuspended(true);
    for (final request in waiting) {
      request.complete(ByteData(0));
    }
    await tester.pump();
  });

  testWidgets('a newly loaded skin image invalidates an existing static recording', (tester) async {
    final directory = (await tester.runAsync(() => Directory.systemTemp.createTemp('bowel-skin-image-')))!;
    addTearDown(() async => directory.delete(recursive: true));
    await tester.runAsync(() async {
      final pixels = Uint8List.fromList([255, 255, 255, 255]);
      final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
      final descriptor = ui.ImageDescriptor.raw(buffer, width: 1, height: 1, pixelFormat: ui.PixelFormat.rgba8888);
      final codec = await descriptor.instantiateCodec();
      final frame = await codec.getNextFrame();
      final bytes = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      await File('${directory.path}/new.png').writeAsBytes(bytes!.buffer.asUint8List());
      frame.image.dispose();
      codec.dispose();
      descriptor.dispose();
      buffer.dispose();
    });

    await tester.pumpWidget(_resourceSurface());
    const size = Size(301, 199);
    final painter = _surfacePainter(tester);
    final first = _paintPictures(painter, size).single;
    final pack = SkinRegistry.instance.of('blueprint');
    final source = pack.json;
    // This pack is used only by the image loader and doesn't enter the registry.
    final local = SkinPack.parse(jsonEncode(source), dir: directory.path);
    await tester.runAsync(() => _loadImage(local, 'new.png'));
    final refreshed = _paintPictures(painter, size).single;
    expect(first.debugDisposed, isTrue);
    expect(refreshed.debugDisposed, isFalse);
    expect(_paintPictures(painter, size), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(refreshed.debugDisposed, isTrue);
  });

  testWidgets('render a contact sheet when preview export is requested', (tester) async {
    final path = Platform.environment['BOWEL_SKIN_PREVIEW'];
    if (path == null) return;
    const tile = Size(240, 300);
    final images = <ui.Image>[];
    final key = GlobalKey();
    await tester.binding.setSurfaceSize(tile);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final id in SkinRegistry.instance.ids) {
      final look = Look.of(id, false);
      await tester.pumpWidget(RepaintBoundary(key: key, child: _surface(id, child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 70, 18, 24),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(skinName(id), style: look.text(24, display: true, weight: 700)),
          const SizedBox(height: 6),
          Text(id, style: look.text(12, color: look.ink2)),
          const Spacer(),
          Adorn(target: 'primary-button', radius: look.r(12), seed: 7, fill: look.accent,
            child: SizedBox(height: 40, child: Center(child: Text('Bowel', style: look.text(15, color: look.onAccent))))),
        ]),
      ))));
      await tester.pump();
      await tester.runAsync(() async {
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        images.add(await boundary.toImage(pixelRatio: 1));
      });
    }
    await tester.runAsync(() async {
      const columns = 4;
      final rows = (images.length / columns).ceil();
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawColor(const Color(0xFF222222), BlendMode.src);
      for (final (i, image) in images.indexed) {
        canvas.drawImage(image, Offset((i % columns) * tile.width, (i ~/ columns) * tile.height), Paint());
      }
      final picture = recorder.endRecording();
      final image = await picture.toImage((tile.width * columns).toInt(), (tile.height * rows).toInt());
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File(path).writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
      picture.dispose();
      for (final image in images) {
        image.dispose();
      }
    });
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
