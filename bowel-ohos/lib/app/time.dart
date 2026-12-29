/// Display timezone only. Stored epochs and platform records remain unchanged.
const beijingZone = 'UTC+8';

/// ISO strings without an offset are treated as UTC, never the device timezone.
/// DateTime values already represent instants; numbers are epoch milliseconds.
DateTime? parseInstant(Object? value) {
  if (value is DateTime) return value.toUtc();
  if (value is num && value.isFinite) {
    return DateTime.fromMillisecondsSinceEpoch(value.toInt(), isUtc: true);
  }
  if (value is! String) return null;
  final text = value.trim();
  final zoned = RegExp(r'(?:[zZ]|[+-]\d{2}:?\d{2})$').hasMatch(text);
  return DateTime.tryParse(zoned ? text : '${text}Z')?.toUtc();
}

/// Returns ISO 8601 with an explicit +08:00 offset; reformatting is idempotent.
String beijingTime(Object? value) {
  final instant = parseInstant(value);
  if (instant == null) return '$value';
  final shifted = instant.add(const Duration(hours: 8));
  return '${shifted.toIso8601String().replaceFirst(RegExp(r'Z$'), '')}+08:00';
}

String beijingClock(Object value) => beijingTime(value).substring(11, 19);

String beijingDisplay(Object value) =>
    beijingTime(value).split('.').first.replaceFirst('T', ' ');

String beijingFileStamp(Object value) =>
    '${beijingTime(value).split('.').first.replaceAll(':', '-')}-UTC+8';

/// Only app-owned ISO line prefixes are converted; the message body is evidence.
String beijingLogPrefixes(String text) => text.replaceAllMapped(
  RegExp(
    r'^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:[zZ]|[+-]\d{2}:?\d{2})?(?=\s|$)',
    multiLine: true,
  ),
  (match) => beijingTime(match[0]),
);
