import 'dart:async';
import 'dart:convert';

import 'package:bowel/app/activity_logs.dart';
import 'package:bowel/app/core.dart';
import 'package:bowel/app/sample.dart' as data;
import 'package:bowel/app/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> _row(int seq, {String? text}) => {
  'seq': seq, 'time': 1797009740654 + seq * 1000,
  'level': 'info', 'text': text ?? 'log $seq',
};

Map<String, Object?> _delta(int first, int last, {String id = 'monitor-a', bool reset = false, int? after}) => {
  'id': id, 'first': first, 'last': last, 'reset': reset,
  'logs': [for (var i = last; i >= first && i > (after ?? first - 1); i--) _row(i)],
};

class _TestApp extends AppState {
  @override
  Future<void> takeLink() async {}
}

void main() {
  test('only the latest 500 rows are retained, with the full cursor', () {
    final cache = ActivityLogs();
    expect(cache.merge(_delta(1, 2000, reset: true)), isTrue);
    final rows = cache.rows;
    expect(rows, hasLength(500));
    expect(rows.first.$3, 'log 2000');
    expect(rows.last.$3, 'log 1501');
    for (var i = 0; i < 20; i++) {
      expect(cache.merge(_delta(1, 2000, after: 2000)), isFalse);
      expect(cache.rows, same(rows));
    }
    expect(cache.cursor, {'id': 'monitor-a', 'after': 2000});
  });

  test('append reuses rows and respects both UI and Go eviction', () {
    final cache = ActivityLogs()..merge(_delta(1, 2000, reset: true));
    final kept = cache.rows[0];
    expect(cache.merge(_delta(3, 2002, after: 2000)), isTrue);
    expect(cache.rows, hasLength(500));
    expect(cache.rows.take(3).map((row) => row.$3), ['log 2002', 'log 2001', 'log 2000']);
    expect(cache.rows[2], same(kept));
    expect(cache.rows.last.$3, 'log 1503');
    expect(cache.merge(_delta(1500, 2002, after: 2002)), isFalse);
    expect(cache.merge(_delta(2001, 2002, after: 2002)), isTrue);
    expect(cache.rows.map((row) => row.$3), ['log 2002', 'log 2001']);
  });

  test('oversized deltas still validate the discarded tail before advancing', () {
    final cache = ActivityLogs()..merge(_delta(1, 2, reset: true));
    final rows = cache.rows;
    final delta = _delta(1, 503, after: 2);
    (delta['logs'] as List).removeLast();
    expect(() => cache.merge(delta), throwsFormatException);
    expect(cache.cursor['after'], 2);
    expect(cache.rows, same(rows));
    expect(cache.merge(_delta(1, 503, after: 2)), isTrue);
    expect(cache.rows, hasLength(500));
    expect(cache.rows.last.$3, 'log 4');
    expect(cache.cursor['after'], 503);
  });

  test('clear advances the boundary and late responses cannot resurrect rows', () {
    final cache = ActivityLogs()..merge(_delta(1, 3, reset: true));
    expect(cache.merge(_delta(4, 3)), isTrue);
    expect(cache.rows, isEmpty);
    final empty = cache.rows;
    expect(cache.merge(_delta(1, 3, reset: true)), isFalse);
    expect(cache.rows, same(empty));
    expect(cache.merge(_delta(4, 4, after: 3)), isTrue);
    expect(cache.rows.map((row) => row.$3), ['log 4']);
  });

  test('falling behind retention and replacing a Monitor both rebuild correctly', () {
    final cache = ActivityLogs()..merge(_delta(1, 2, reset: true));
    expect(cache.merge(_delta(100, 2099, reset: true)), isTrue);
    expect(cache.rows.length, 500);
    expect(cache.rows.last.$3, 'log 1600');
    expect(cache.merge(_delta(1, 2, id: 'monitor-b', reset: true)), isTrue);
    expect(cache.rows.map((row) => row.$3), ['log 2', 'log 1']);
    expect(cache.cursor, {'id': 'monitor-b', 'after': 2});
  });

  test('overlapping deltas do not duplicate rows and old snapshots do not rewind', () {
    final cache = ActivityLogs()..merge(_delta(1, 3, reset: true));
    expect(cache.merge(_delta(1, 5, after: 2)), isTrue);
    expect(cache.rows.map((row) => row.$3), ['log 5', 'log 4', 'log 3', 'log 2', 'log 1']);
    final rows = cache.rows;
    expect(cache.merge(_delta(1, 4, after: 3)), isFalse);
    expect(cache.rows, same(rows));
    expect(cache.cursor['after'], 5);
  });

  test('malformed and incomplete deltas retain rows and cursor for retry', () {
    final cache = ActivityLogs()..merge(_delta(1, 3, reset: true));
    final rows = cache.rows;
    final cursor = cache.cursor;
    for (final bad in [
      {..._delta(1, 5), 'logs': [_row(5)]},
      {..._delta(1, 5), 'logs': [_row(4), _row(5)]},
      {..._delta(1, 5), 'logs': [_row(5), {..._row(4), 'time': 'invalid'}]},
      {..._delta(1, 5), 'first': 8},
      _delta(1, 2, id: 'monitor-b'),
    ]) {
      expect(() => cache.merge(bad), throwsA(anything));
      expect(cache.rows, same(rows));
      expect(cache.cursor, cursor);
    }
    expect(cache.merge(_delta(1, 5, after: 3)), isTrue);
  });

  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('bowel/core');
  late _TestApp app;
  late List<Map> requests;
  late Future<Object?> Function(Map) read;

  setUp(() {
    Core.instance.live = false;
    Core.instance.onEmit = null;
    requests = [];
    read = (_) async => _delta(1, 1, reset: true);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'call') {
        final args = call.arguments as Map;
        if (args['method'] == 'view') return '{"vpn":"off","language":"en"}';
        if (args['method'] == 'logsDelta') {
          final cursor = jsonDecode(args['payload'] as String) as Map;
          requests.add(cursor);
          return jsonEncode(await read(cursor));
        }
        if (args['method'] == 'logs') fail('activity must not poll the complete log buffer');
        return 'null';
      }
      return null;
    });
    app = _TestApp();
  });

  tearDown(() {
    if (!appDisposed) app.dispose();
    appDisposed = false;
    Core.instance.live = false;
    Core.instance.onEmit = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  void refresh() => Core.instance.onEmit!('view', {'vpn': 'off', 'language': 'en'});

  testWidgets('in-flight refreshes coalesce and follow the completed cursor', (tester) async {
    final first = Completer<Object?>();
    read = (_) => first.future;
    await app.attachCore();
    await tester.pump();
    for (var i = 0; i < 10; i++) { refresh(); }
    await tester.pump();
    expect(requests, hasLength(1));
    final completedReads = <Map>[];
    read = (cursor) async {
      completedReads.add(cursor);
      return _delta(1, 2, after: 1);
    };
    first.complete(_delta(1, 1, reset: true));
    // The second MethodChannel exchange starts after the first one completes.
    for (var i = 0; i < 10 && data.logs.length != 2; i++) {
      await tester.pump();
    }
    expect(requests, hasLength(2));
    expect(completedReads, [{'id': 'monitor-a', 'after': 1}]);
    expect(data.logs.map((row) => row.$3), ['log 2', 'log 1']);
    final rows = data.logs;
    read = (_) async => _delta(1, 2, after: 2);
    refresh();
    await tester.pump();
    expect(data.logs, same(rows));
  });

  testWidgets('heartbeat evicts expired rows without new logs and pause keeps its snapshot', (tester) async {
    final deadline = DateTime.now().millisecondsSinceEpoch - 1;
    read = (_) async => {..._delta(1, 2, reset: true), 'expiresAt': deadline};
    await app.attachCore();
    await tester.pumpAndSettle();
    expect(data.logs, hasLength(2));
    read = (_) async => {..._delta(3, 2), 'expiresAt': 0};
    app.paused = true;
    await tester.pump(const Duration(seconds: 2));
    Core.instance.onEmit!('tick', <String, Object?>{});
    await tester.pumpAndSettle();
    expect(requests, hasLength(1));
    expect(data.logs, hasLength(2));
    app.paused = false;
    Core.instance.onEmit!('tick', <String, Object?>{});
    await tester.pumpAndSettle();
    expect(requests, hasLength(2));
    expect(data.logs, isEmpty);
    Core.instance.onEmit!('tick', <String, Object?>{});
    await tester.pumpAndSettle();
    expect(requests, hasLength(2), reason: 'empty windows need no expiry polling');
  });

  testWidgets('read errors preserve visible rows and the next request retries the same cursor', (tester) async {
    await app.attachCore();
    await tester.pump();
    final rows = data.logs;
    read = (_) async => throw PlatformException(code: 'unavailable');
    refresh();
    await tester.pump();
    expect(data.logs, same(rows));
    read = (cursor) async {
      expect(cursor['after'], 1);
      return _delta(1, 2, after: 1);
    };
    refresh();
    await tester.pump();
    expect(data.logs.first.$3, 'log 2');
  });

  testWidgets('paused and disposed pages do not commit a late log response', (tester) async {
    final pending = Completer<Object?>();
    read = (_) => pending.future;
    await app.attachCore();
    await tester.pump();
    app.paused = true;
    pending.complete(_delta(1, 1, reset: true));
    await tester.pump();
    expect(data.logs, isEmpty);
    app.paused = false;
    final late = Completer<Object?>();
    read = (_) => late.future;
    refresh();
    await tester.pump();
    app.dispose();
    appDisposed = true;
    late.complete(_delta(1, 2, reset: true));
    await tester.pump();
    expect(data.logs, isEmpty);
    expect(tester.takeException(), isNull);
  });
}

bool appDisposed = false;
