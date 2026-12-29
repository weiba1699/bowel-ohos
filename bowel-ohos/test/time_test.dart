import 'package:flutter_test/flutter_test.dart';

import 'package:bowel/app/time.dart';

void main() {
  test('Z, offsets and naive UTC strings describe the same instant', () {
    for (final input in [
      '2026-12-11T17:22:20.654Z',
      '2026-12-12T01:22:20.654+08:00',
      '2026-12-11T12:22:20.654-05:00',
      '2026-12-12T02:22:20.654+0900',
      '2026-12-11T17:22:20.654',
      DateTime.utc(2026, 12, 11, 17, 22, 20, 654),
      1797009740654,
    ]) {
      expect(
        beijingTime(input),
        '2026-12-12T01:22:20.654+08:00',
        reason: '$input',
      );
      expect(beijingClock(input), '01:22:20', reason: '$input');
      expect(beijingDisplay(input), '2026-12-12 01:22:20');
    }
  });

  test(
    'crosses year boundary and reformats without adding eight hours twice',
    () {
      final formatted = beijingTime('2026-12-31T20:59:58.123456Z');
      expect(formatted, '2027-01-01T04:59:58.123456+08:00');
      expect(beijingTime(formatted), formatted);
      expect(beijingTime(beijingTime(formatted)), formatted);
      expect(
        beijingFileStamp('2026-12-31T20:59:58.123456Z'),
        '2027-01-01T04-59-58-UTC+8',
      );
    },
  );

  test(
    'explicit offsets, including daylight saving offsets, ignore host TZ',
    () {
      for (final input in [
        '2026-07-01T12:00:00-04:00',
        '2026-07-01T17:00:00+01:00',
        '2026-07-02T01:00:00+09:00',
      ]) {
        expect(beijingTime(input), '2026-07-02T00:00:00.000+08:00');
      }
    },
  );

  test(
    'owned log prefixes convert once without changing timestamp-like bodies',
    () {
      const text =
          '2026-12-11T17:22:20.654Z event at=2026-12-11T17:00:00Z\n'
          '2026-12-11T17:23:00 event\n'
          '#00 pc 0x1234 libapp.so (BuildId: abcdef12)\n'
          'external timestamp 2026-12-11T17:22:20Z';
      final formatted = beijingLogPrefixes(text);
      expect(
        formatted,
        startsWith(
          '2026-12-12T01:22:20.654+08:00 event at=2026-12-11T17:00:00Z',
        ),
      );
      expect(formatted, contains('2026-12-12T01:23:00.000+08:00 event'));
      expect(
        formatted,
        contains('#00 pc 0x1234 libapp.so (BuildId: abcdef12)'),
      );
      expect(formatted, endsWith('external timestamp 2026-12-11T17:22:20Z'));
      expect(beijingLogPrefixes(formatted), formatted);
    },
  );

  test('unrecognized input stays available as evidence', () {
    expect(parseInstant('not a timestamp'), isNull);
    expect(beijingTime('not a timestamp'), 'not a timestamp');
  });
}
