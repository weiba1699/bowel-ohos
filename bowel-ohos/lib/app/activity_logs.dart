import 'dart:math' show min;

import 'time.dart';

/// Only the newest rows are formatted here. The cursor tracks the full Go window.
class ActivityLogs {
  static const _limit = 500;
  String _id = '';
  int _first = 1, _last = 0;
  List<(String, String, String)> _rows = const [];

  Map<String, Object?> get cursor => {'id': _id, 'after': _last};
  List<(String, String, String)> get rows => _rows;

  void clear() {
    _id = '';
    _first = 1;
    _last = 0;
    _rows = const [];
  }

  /// Returns whether rows changed. Decode failures leave both rows and cursor.
  bool merge(Map delta) {
    final id = delta['id'] as String;
    final first = delta['first'] as int, last = delta['last'] as int;
    final reset = delta['reset'] as bool;
    final incoming = delta['logs'] as List;
    if (id.isEmpty || first < 1 || last < 0 || first > last + 1) {
      throw const FormatException('invalid log window');
    }
    final same = id == _id;
    if (!same && !reset) throw const FormatException('missing log reset');
    // A delayed response cannot resurrect cleared/evicted rows or rewind seq.
    if (same && (last < _last || first < _first)) return false;
    if (same && last == _last && first == _first) return false;

    final after = same && _last >= first - 1 ? _last : first - 1;
    final added = <(String, String, String)>[];
    var expected = last;
    for (final raw in incoming) {
      final m = raw as Map;
      final seq = m['seq'] as int;
      if (seq <= after) continue; // overlapping replies don't reformat old rows
      if (seq != expected || seq < first) throw const FormatException('invalid log sequence');
      final time = m['time'] as int;
      final level = m['level'] as String, text = m['text'] as String;
      if (added.length < _limit) added.add((beijingClock(time), level, text));
      expected--;
    }
    if (expected != after) throw const FormatException('incomplete log delta');
    final kept = same ? (_last - first + 1).clamp(0, min(_rows.length, _limit - added.length)).toInt() : 0;
    final changed = added.isNotEmpty || kept != _rows.length;
    if (changed) _rows = [...added, ..._rows.take(kept)];
    _id = id;
    _first = first;
    _last = last;
    return changed;
  }
}
