import 'dart:convert';
import 'dart:io' show InternetAddress, InternetAddressType;
import 'dart:isolate';
import 'dart:math' show max, min;

import 'i18n.dart';
import 'time.dart';

String diagnosticConnectionState(Map<String, dynamic> report) {
  if (report['state'] == 'target_missing') return probeUrlNotSet;
  if (report['state'] == 'degraded') return tr('重连中', 'Reconnecting');
  if (report['recovering'] == true || report['state'] == 'recovering') {
    return tr('正在恢复连接', 'Reconnecting');
  }
  return switch (report['state']) {
    'on' => tr('已连接', 'Connected'),
    'verifying' => tr('连接中', 'Connecting'),
    'off' => tr('未连接', 'Disconnected'),
    'starting' => tr('正在连接', 'Connecting'),
    'stopping' => tr('正在断开', 'Disconnecting'),
    _ => tr('状态未知', 'Unknown'),
  };
}

String diagnosticBackgroundState(Map<String, dynamic> report) => switch (report['bgTask']) {
  'running' => tr('运行中', 'Running'),
  'suspended' => tr('已暂停', 'Paused'),
  'off' => tr('未运行', 'Not running'),
  _ => tr('状态未知', 'Unknown'),
};

/// Platform exit records are historical; a previous crash does not mean the current VPN failed.
({String value, DateTime? at}) diagnosticLastExit(Map<String, dynamic> report) {
  final raw = report['entryLaunch'];
  Map? launch;
  try {
    final decoded = raw is String && raw.isNotEmpty ? jsonDecode(raw) : raw;
    if (decoded is Map) launch = decoded;
  } on FormatException {
    // Older reports may not contain a complete platform record.
  }
  if (launch == null || !launch.containsKey('lastExitReason')) {
    return (value: tr('没有退出记录', 'No exit record'), at: null);
  }
  final details = launch['lastExitDetailInfo'];
  final timestamp = details is Map ? details['timestamp'] : null;
  final at = timestamp is num && timestamp > 0
      ? DateTime.fromMillisecondsSinceEpoch(timestamp.toInt(), isUtc: true) : null;
  final value = switch (launch['lastExitReason']) {
    1 || 5 => tr('应用无响应', 'App stopped responding'),
    2 => tr('正常退出', 'Normal exit'),
    3 || 4 => tr('应用崩溃', 'App crashed'),
    6 || 7 => tr('系统释放了应用资源', 'Stopped by system resource management'),
    8 => tr('应用更新', 'App updated'),
    9 => tr('用户关闭了应用', 'Closed by user'),
    10 => tr('进程被终止', 'Process terminated'),
    _ => tr('状态未知', 'Unknown'),
  };
  return (value: value, at: at);
}

/// One format for copying and exporting. Full output keeps each complete record once.
String diagnosticText(Map<String, dynamic> report, String raw, {
  required DateTime at,
  required bool redact,
  Iterable<String> names = const [],
}) {
  final b = StringBuffer('Bowel diagnostics ${beijingTime(at)} ($beijingZone)\n');
  final privateNames = [...names, '${report['exit'] ?? ''}'];
  b.writeln('Display times: $beijingZone (+08:00); naive ISO input is UTC. Raw logs and external system stack text appear once and retain source timestamps.');
  b.writeln('--- readable timeline ($beijingZone) ---');
  for (final key in ['dataPlane', 'extExit', 'entryLaunch', 'tempLaunch']) {
    if (report.containsKey(key)) b.writeln('${key}Beijing=${_timeView(report[key])}');
  }
  b.writeln('--- source records ---');
  for (final (label, key) in [
    ('vpn.status', 'status'), ('vpn.state', 'state'), ('isRunning', 'isRunning'),
    ('control', 'control'), ('bgTask', 'bgTask'), ('auth', 'auth'),
    ('dataPlane', 'dataPlane'), ('extExit', 'extExit'),
  ]) {
    b.writeln('$label=${report[key]}');
  }
  for (final key in ['recovering', 'vpnBinding', 'keepAlive', 'pendingCoreJobs']) {
    if (report.containsKey(key)) b.writeln('$key=${jsonEncode(report[key])}');
  }
  for (final key in ['entryLaunch', 'tempLaunch', 'systemFaults', 'diagnosticBuild']) {
    if (!report.containsKey(key)) continue;
    final value = report[key];
    b.writeln('$key=${redact && (key == 'systemFaults' || key == 'diagnosticBuild')
        ? jsonEncode(_redactValue(_decoded(value), privateNames)) : value}');
  }
  b.writeln('core=${report['core']}');
  b.writeln('nodes=${report['nodes']} providers=${report['providers']} routes=${report['routes']} rules=${report['rules']}');
  for (final key in ['exit', 'logs', 'viewError', 'lastLost']) {
    b.writeln('$key=${report[key]}');
  }
  final coreLogs = report['coreLogs'] as String?;
  if (coreLogs != null && coreLogs.isNotEmpty) {
    b.writeln('--- core logs ---');
    b.writeln(coreLogs);
  }
  final vpnEvents = report['vpnEvents'] as String?;
  if (vpnEvents != null && vpnEvents.isNotEmpty) {
    b.writeln('--- vpn lifecycle ---');
    b.writeln(vpnEvents);
  }
  b.writeln('--- log ---');
  b.write(raw);
  final text = b.toString();
  return redact ? redactDiagnostics(text, names: privateNames) : text;
}

/// Redact complete values before the page limits its preview. Build metadata is
/// separate from clearable logs, and an empty watcher is not a fault record.
({String logs, String faults, String build}) diagnosticDetails(Map<String, dynamic> report, String raw, {
  Iterable<String> names = const [],
}) {
  final privateNames = [...names, '${report['exit'] ?? ''}'];
  final coreLogs = report['coreLogs'] as String? ?? '';
  final vpnEvents = report['vpnEvents'] as String? ?? '';
  final logs = StringBuffer();
  if (coreLogs.isNotEmpty && coreLogs.trim() != '[]') logs.writeln('--- core logs ($beijingZone) ---\n${_timeView(coreLogs)}');
  if (vpnEvents.isNotEmpty) logs.writeln('--- vpn lifecycle ($beijingZone) ---\n${_timeView(vpnEvents)}');
  if (logs.isNotEmpty) logs.writeln('--- app log ($beijingZone) ---');
  logs.write(_timeView(raw));
  final faults = _redactValue(_timeFields(_decoded(report['systemFaults'])), privateNames);
  final faultText = StringBuffer();
  if (faults is Map) {
    final events = faults['events'];
    final empty = faults['state'] == 'watching' && events is List && events.isEmpty
        && (faults['error'] == null || faults['error'] == '');
    if (!empty) {
      faultText.writeln(jsonEncode({for (final entry in faults.entries) if (entry.key != 'events') entry.key: entry.value}));
      if (events is List) {
        for (final event in events) {
          if (event is! Map) {
            faultText.writeln(jsonEncode(event));
            continue;
          }
          faultText.writeln(jsonEncode({for (final entry in event.entries) if (entry.key != 'logs') entry.key: entry.value}));
          final entries = event['logs'];
          if (entries is! List) continue;
          for (final log in entries) {
            if (log is! Map) {
              faultText.writeln(jsonEncode(log));
              continue;
            }
            faultText.writeln(jsonEncode({for (final entry in log.entries) if (entry.key != 'text') entry.key: entry.value}));
            if (log['text'] is String && (log['text'] as String).isNotEmpty) faultText.writeln(log['text']);
          }
        }
      }
    }
  } else if (faults != null && faults != '') {
    faultText.write(faults);
  }
  final build = _redactValue(_timeFields(_decoded(report['diagnosticBuild'])), privateNames);
  return (
    logs: redactDiagnostics(logs.toString(), names: privateNames),
    faults: faultText.isEmpty ? '' : redactDiagnostics(faultText.toString().trimRight(), names: privateNames),
    build: build == null || build == '' ? '' : redactDiagnostics(const JsonEncoder.withIndent('  ').convert(build), names: privateNames),
  );
}

typedef DiagnosticPreview = ({String logs, String faults, String build, bool truncated});

/// Only the bounded, fully redacted preview returns to the UI isolate.
Future<DiagnosticPreview> prepareDiagnosticPreview(Map<String, dynamic> report, String raw, {
  Iterable<String> names = const [],
}) {
  final privateNames = names.toList();
  return Isolate.run(() => diagnosticPreview(report, raw, names: privateNames));
}

DiagnosticPreview diagnosticPreview(Map<String, dynamic> report, String raw, {
  Iterable<String> names = const [],
}) {
  final details = diagnosticDetails(report, raw, names: names);
  final sections = [details.logs, details.faults, details.build];
  var remaining = 12000;
  final preview = <String>[];
  for (final (index, text) in sections.indexed) {
    final reserved = sections.skip(index + 1).fold<int>(0, (sum, value) => sum + min(value.length, 4000));
    final limit = remaining - reserved;
    final shown = text.length <= limit ? text : '${text.substring(0, (limit - 3) ~/ 2)}\n…\n${text.substring(text.length - (limit - 3 - (limit - 3) ~/ 2))}';
    preview.add(shown);
    remaining -= shown.length;
  }
  return (logs: preview[0], faults: preview[1], build: preview[2],
    truncated: sections.fold<int>(0, (sum, text) => sum + text.length) > 12000);
}

Future<String> prepareDiagnosticText(Map<String, dynamic> report, String raw, {
  required DateTime at,
  required bool redact,
  Iterable<String> names = const [],
}) {
  final privateNames = names.toList();
  return Isolate.run(() => diagnosticText(report, raw, at: at, redact: redact, names: privateNames));
}

/// Add readable companions without replacing raw epochs/ISO fields. Log text,
/// messages and build identifiers are deliberately not searched for timestamps.
const _timeKeys = {'at', 'time', 'timestamp', 'updatedAt', 'receivedAt', 'clearedAt',
  'builtAt', 'startedAt', 'endedAt', 'createdAt', 'lastLostAt'};

Object? _timeFields(Object? value) {
  if (value is List) return [for (final item in value) _timeFields(item)];
  if (value is! Map) return value;
  return {
    for (final entry in value.entries) ...{
      entry.key: _timeFields(entry.value),
      if (_timeKeys.contains(entry.key) && parseInstant(entry.value) != null &&
          (entry.value is! num || (entry.value as num) > 0))
        '${entry.key}Beijing': beijingTime(entry.value),
    },
  };
}

/// App log lines can also contain complete JSON snapshots. Only an entire JSON
/// value after a log delimiter is decoded; error/stack bodies stay intact.
String _timeView(Object? value) {
  final decoded = _decoded(value);
  if (decoded is Map || decoded is List) return jsonEncode(_timeFields(decoded));
  if (value is! String) return '$value';
  final prefixed = beijingLogPrefixes(value);
  return prefixed.split('\n').map((line) {
    final start = line.indexOf(RegExp(r'[\{\[]'));
    if (start < 0) return line;
    final before = line.substring(0, start);
    if (!before.endsWith('=') && !before.endsWith(' -> ') && !before.endsWith('ability launch: ')) return line;
    final body = _decoded(line.substring(start));
    if (body is! Map && body is! List) return line;
    return '$before${jsonEncode(_timeFields(body))}';
  }).join('\n');
}

Object? _decoded(Object? value) {
  if (value is String && value.isNotEmpty) {
    try {
      return jsonDecode(value);
    } on FormatException {
      // A partial/older host response must still be exportable and redacted.
    }
  }
  return value;
}

const _privateKeys = r'session(?:Id)?|vpnId|tunFd|exit|node|provider|providerName|name|source|url|uri|host|hostname|server|address|ip|uuid|user(?:name)?|password|passwd|token|access_token|refresh_token|secret|key|authorization|auth|subscription';
final _privateKey = RegExp('^(?:$_privateKeys)\$', caseSensitive: false);
final _sourceHash = RegExp(r'^[a-f0-9]{7,64}$', caseSensitive: false);
final _sourceFile = RegExp(r'^(?:[^\s"<>]*[\\/])?[a-z0-9_+-]+\.(?:abc|ets|dart)(?::[0-9]+(?::[0-9]+)?)?$', caseSensitive: false);
bool _isSourceFile(String value) => !value.contains('://') && _sourceFile.hasMatch(value.replaceAll('\\', '/').split('/').last);
final _codeBasename = RegExp(r'^(?:lib[a-z0-9_+-]+\.so(?:\.[0-9]+)*|[a-z0-9_+-]+\.(?:abc|ets|dart))(?::[0-9]+(?::[0-9]+)?)?$', caseSensitive: false);
final _buildId = RegExp(r'^[a-f0-9][a-f0-9-]{6,}$', caseSensitive: false);

Object? _redactValue(Object? value, Iterable<String> names, [String key = '']) {
  if ((key.toLowerCase() == 'buildid' || key.toLowerCase() == 'build_id') && value is String && _buildId.hasMatch(value)) return value;
  if (_privateKey.hasMatch(key)) {
    if (key.toLowerCase() != 'source' || value is! String || (!_sourceHash.hasMatch(value) && !_isSourceFile(value))) {
      // A source map contains per-file hashes rather than subscription data.
      if (key.toLowerCase() != 'source' || value is! Map) return '<redacted>';
    }
  }
  if (value is Map) return {for (final entry in value.entries) entry.key: _redactValue(entry.value, names, '${entry.key}')};
  if (value is List) return [for (final item in value) _redactValue(item, names)];
  if (value is String) {
    if (const {'file', 'module', 'library', 'source'}.contains(key.toLowerCase()) && _codeBasename.hasMatch(value)) return value;
    final decoded = _decoded(value);
    if (decoded is Map || decoded is List) return jsonEncode(_redactValue(decoded, names));
    return redactDiagnostics(value, names: names);
  }
  return value;
}

/// Covers mixed plain text, stacks and truncated JSON from self-check logs.
String redactDiagnostics(String text, {Iterable<String> names = const []}) {
  const hidden = '<redacted>';
  var out = text;
  final known = names.where((name) => name.isNotEmpty).toSet().toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  out = out.replaceAllMapped(
    RegExp('("($_privateKeys)"\\s*:\\s*")(?:\\\\.|[^"\\\\])*(?:"|\$)', caseSensitive: false, multiLine: true),
    (m) {
      if (m[2]!.toLowerCase() == 'source') {
        try {
          final value = jsonDecode(m[0]!.substring(m[1]!.length - 1));
          if (value is String && (_sourceHash.hasMatch(value) || _isSourceFile(value))) return m[0]!;
        } on FormatException {
          // Incomplete sensitive values are hidden by default.
        }
      }
      return '${m[1]}$hidden"';
    },
  );
  out = out.replaceAllMapped(
    RegExp('("(?:session(?:Id)?|vpnId|tunFd)"\\s*:\\s*)-?[0-9]+', caseSensitive: false),
    (m) => '${m[1]}"$hidden"',
  );
  out = out.replaceAllMapped(
    RegExp(r'\b((?:vpn\.)?(?:session(?:Id)?|vpnId|tunFd|exit)|token|access_token|refresh_token|secret|password|passwd|uuid|username|auth|key)(\s*[=:]\s*)(?:"[^"\r\n]*"|[^\s,;)&\r\n]+)', caseSensitive: false),
    (m) => '${m[1]}${m[2]}$hidden',
  );
  out = out.replaceAllMapped(
    RegExp(r'^(exit=).*$', multiLine: true), (m) => '${m[1]}$hidden',
  );
  out = out.replaceAll(RegExp(r'\b[0-9]{10,}_[0-9]+\b'), hidden);
  out = out.replaceAll(RegExp(r'\b(?:https?|ss|ssr|vmess|vless|trojan|hysteria2?|hy2|tuic|socks5?)://[^\s"<>]+', caseSensitive: false), '<url>');
  out = out.replaceAll(RegExp(r'\b(?:Bearer|Basic)\s+[a-z0-9+/=_\-.]+', caseSensitive: false), '<authorization>');

  // UUIDs can be unlabelled credentials. A BuildId is useful for symbolication.
  final buildIds = <String>[];
  out = out.replaceAllMapped(
    RegExp(r'\b(build[_ -]?id["\x27]?\s*[:=]\s*["\x27(]?)([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})\b', caseSensitive: false),
    (m) { buildIds.add(m[2]!); return '${m[1]}\u0001${buildIds.length - 1}\u0002'; },
  );
  out = out.replaceAll(RegExp(r'\b[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\b', caseSensitive: false), hidden);

  // Strip personal directories in both plain and JSON-escaped paths, retaining
  // only a recognizable code filename. Other sandbox files keep no basename.
  out = out.replaceAllMapped(
    RegExp(r'''(?:[a-zA-Z]:[\\/]+|/(?:data|storage|Users|home|private|mnt)/|\\\\)(?:[^\\/"'<>\r\n()\[\]{};]*[\\/]+)*[^\s"'<>\r\n()\[\]{};]*'''),
    (m) {
      final path = m[0]!.replaceAll('\\', '/');
      final file = path.split('/').where((part) => part.isNotEmpty).lastOrNull ?? '';
      final identifier = RegExp(r'^(?:lib[a-z0-9_+-]+\.so(?:\.[0-9]+)*|[a-z0-9_+-]+\.(?:abc|ets|dart))(?::[0-9]+(?::[0-9]+)?)?(?:[),\]}])?$', caseSensitive: false);
      return identifier.hasMatch(file) ? '<path>/$file' : '<path>';
    },
  );
  out = out.replaceAll(RegExp(r'(?<![\w.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![\w.])'), '<ip>');
  out = out.replaceAllMapped(
    RegExp(r'(?<![\w:])\[?[:0-9a-fA-F.]+(?:%[a-zA-Z0-9]+)?\]?(?![\w:])'),
    (m) {
      var value = m[0]!;
      if (value.startsWith('[') && value.endsWith(']')) value = value.substring(1, value.length - 1);
      final address = InternetAddress.tryParse(value.split('%').first);
      return address?.type == InternetAddressType.IPv6 ? '<ipv6>' : m[0]!;
    },
  );
  out = out.replaceAllMapped(
    RegExp(r'\b(?:[a-z0-9_](?:[a-z0-9_-]*[a-z0-9_])?\.)+[a-z]{2,63}\b', caseSensitive: false),
    (m) {
      final value = m[0]!;
      final lower = value.toLowerCase();
      if (const {'vpn.status', 'vpn.state', 'vpn.session', 'vpn.tunfd', 'vpn.heartbeatage'}.contains(lower)) return value;
      // No general .so/.dart TLD exemption: require a basename in a code
      // location or stack frame, never an arbitrary dotted hostname.
      final before = out.substring(max(0, m.start - 400), m.start);
      final after = out.substring(m.end, min(out.length, m.end + 12));
      final frame = RegExp(r'(?:#[0-9]+|\bpc\s+[a-f0-9x]+).*$', caseSensitive: false).hasMatch(before.split('\n').last);
      final fileField = RegExp(r'"(?:library|module|path|file|source)"\s*:\s*"$', caseSensitive: false).hasMatch(before);
      final location = before.endsWith('/') || before.endsWith('\\') || fileField;
      if (RegExp(r'^lib[a-z0-9_+-]+\.so$', caseSensitive: false).hasMatch(value) && (location || frame)) return value;
      if (_sourceFile.hasMatch(value) && (location || RegExp(r'^:[0-9]').hasMatch(after))) return value;
      if (frame && (RegExp(r'^\s*\(').hasMatch(after) ||
          (before.endsWith('(') && RegExp(r'^\+[0-9]+\)').hasMatch(after)))) {
        return value;
      }
      return '<host>';
    },
  );
  for (final (index, buildId) in buildIds.indexed) {
    out = out.replaceAll('\u0001$index\u0002', buildId);
  }
  for (final name in known) {
    out = out.replaceAll(name, hidden);
    final escaped = jsonEncode(name);
    out = out.replaceAll(escaped.substring(1, escaped.length - 1), hidden);
  }
  return out;
}
