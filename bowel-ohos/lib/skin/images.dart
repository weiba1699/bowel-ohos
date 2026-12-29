import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'pack.dart';
import 'registry.dart';

/// A pack's picture, ready to draw: a PNG or WebP, or an SVG.
class SkinImage {
  SkinImage.raster(ui.Image this._raster) : _svg = null;
  SkinImage.svg(PictureInfo this._svg) : _raster = null;

  final ui.Image? _raster;
  final PictureInfo? _svg;

  Size get size => _raster != null ? Size(_raster.width.toDouble(), _raster.height.toDouble()) : _svg!.size;

  int get _bytes => _raster != null ? _raster.width * _raster.height * 4 : _svg!.picture.approximateBytesUsed;

  void dispose() {
    _raster?.dispose();
    _svg?.picture.dispose();
  }

  /// Draws it into [box] as [fit] says: fill, contain, cover or tile.
  void paint(Canvas c, Rect box, String fit, Alignment align, double alpha) {
    final s = size;
    if (s.isEmpty || box.isEmpty) return;
    c.save();
    c.clipRect(box);
    if (alpha < 1) c.saveLayer(box, Paint()..color = Color.fromRGBO(0, 0, 0, alpha));
    if (fit == 'tile') {
      for (var y = box.top; y < box.bottom; y += s.height) {
        for (var x = box.left; x < box.right; x += s.width) {
          _draw(c, Rect.fromLTWH(x, y, s.width, s.height));
        }
      }
    } else {
      final fs = applyBoxFit(switch (fit) { 'contain' => BoxFit.contain, 'cover' => BoxFit.cover, _ => BoxFit.fill }, s, box.size);
      _draw(c, align.inscribe(fs.destination, box));
    }
    if (alpha < 1) c.restore();
    c.restore();
  }

  void _draw(Canvas c, Rect dst) {
    if (_raster != null) {
      c.drawImageRect(_raster, Offset.zero & size, dst, Paint()..filterQuality = FilterQuality.medium);
      return;
    }
    c.save();
    c.translate(dst.left, dst.top);
    c.scale(dst.width / size.width, dst.height / size.height);
    c.drawPicture(_svg!.picture);
    c.restore();
  }
}

/// The pictures packs name, loaded once each. A drawing asks for one with
/// [get]; the first time it isn't there yet, and everything listening
/// repaints when it is.
class SkinImages extends ChangeNotifier {
  SkinImages._();
  static final instance = SkinImages._();

  // SkinDraw bypasses Flutter's ImageCache. Bound the in-flight keys as well
  // as retained pixels, and never refill the cache from an old decode.
  static const _maxEntries = 16;
  static const _maxBytes = 8 * 1024 * 1024;
  final _done = <String, SkinImage?>{};
  final _pending = <String>{};
  int _bytes = 0, _generation = 0;
  bool _suspended = false;
  (String, SkinImage)? _preview;

  bool get suspended => _suspended;
  int get generation => _generation;

  void setSuspended(bool value) {
    if (_suspended == value) return;
    _suspended = value;
    if (value) {
      clear(keepPreview: true);
    } else {
      notifyListeners();
    }
  }

  void clear({bool keepPreview = false}) {
    _generation++;
    // A second pause can arrive while the previous reload is still pending.
    // Retain that same preview until it is replaced or memory is tight.
    if (!keepPreview || _done.isNotEmpty) {
      _preview?.$2.dispose();
      _preview = null;
    }
    // Keep at most one small raster for the first visible frame. A memory
    // warning drops it too, even if the app is already paused.
    if (keepPreview && _done.isNotEmpty) {
      final key = _done.keys.last;
      final image = _done[key];
      if (image != null && image._raster != null && image._bytes <= 3 * 1024 * 1024) {
        _preview = (key, image);
        _done.remove(key);
      }
    }
    for (final image in _done.values) {
      image?.dispose();
    }
    _pending.clear();
    _done.clear();
    _bytes = 0;
    notifyListeners();
  }

  /// How many pictures have arrived; a drawing recorded before the last
  /// one may be missing it.
  int get loaded => _loaded;
  int _loaded = 0;

  SkinImage? get(SkinPack pack, String src) {
    if (_suspended) return null;
    final key = '${pack.asset ?? pack.dir}|$src';
    if (_done.containsKey(key)) {
      final image = _done.remove(key);
      _done[key] = image;
      return image;
    }
    if (_preview != null && _preview!.$1 != key) {
      _preview!.$2.dispose();
      _preview = null;
    }
    final preview = _preview?.$2;
    if (_pending.length >= 2 || !_pending.add(key)) return preview;
    final generation = _generation;
    _load(pack, src, generation).then((img) {
      if (generation != _generation) {
        img?.dispose();
        return;
      }
      _pending.remove(key);
      if (_preview != null) {
        if (img == null && preview != null) {
          img = preview;
        } else {
          _preview!.$2.dispose();
        }
        _preview = null;
      }
      if (img != null && img._bytes > _maxBytes) {
        img.dispose();
        img = null;
      }
      final bytes = img?._bytes ?? 0;
      while (_done.length >= _maxEntries || _bytes + bytes > _maxBytes) {
        final oldest = _done.remove(_done.keys.first);
        if (oldest != null) {
          _bytes -= oldest._bytes;
          oldest.dispose();
        }
      }
      _bytes += bytes;
      _done[key] = img;
      if (img != null) {
        _loaded++;
        notifyListeners();
      }
    });
    return preview;
  }

  Future<SkinImage?> _load(SkinPack pack, String src, int generation) async {
    // a pack's own folder only: no way up, no absolute paths
    if (src.contains('..') || src.startsWith('/') || src.contains('\\')) return null;
    try {
      final Uint8List bytes;
      if (pack.asset != null) {
        bytes = (await rootBundle.load(builtinAsset(pack.asset!, src))).buffer.asUint8List();
      } else {
        bytes = await File('${pack.dir}/$src').readAsBytes();
      }
      if (generation != _generation) return null;
      if (src.toLowerCase().endsWith('.svg')) {
        return SkinImage.svg(await vg.loadPicture(SvgBytesLoader(bytes), null));
      }
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      if (generation != _generation) {
        buffer.dispose();
        return null;
      }
      final codec = await ui.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: (width, height) {
          final bytes = width * height * 4;
          if (bytes <= _maxBytes) return const ui.TargetImageSize();
          final scale = math.sqrt(_maxBytes / bytes);
          return ui.TargetImageSize(
            width: math.max(1, (width * scale).floor()),
            height: math.max(1, (height * scale).floor()),
          );
        },
      );
      try {
        if (generation != _generation) return null;
        return SkinImage.raster((await codec.getNextFrame()).image);
      } finally {
        codec.dispose();
      }
    } catch (e) {
      debugPrint('skin ${pack.id}: $src: $e');
      return null;
    }
  }
}
