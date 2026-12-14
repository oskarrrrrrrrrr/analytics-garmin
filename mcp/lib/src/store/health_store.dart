// File-based cache under ~/.local/share/health-mcp/:
//
//   days/YYYY-MM-DD.json    one DayRecord per calendar day (input + extras)
//   evals/YYYY-MM-DD.json   that day's OpenStrap evaluation (GarminDayEvaluation.toJson)
//   state.json              last sync, diagnostics, Garmin profile meta, and
//                           `dirty_from`: the earliest day whose evaluation is
//                           out of date
//
// Plain JSON on purpose: no native SQLite library to ship, trivially
// inspectable, and a year of days is a few MB.

import 'dart:convert';
import 'dart:io';

import '../paths.dart';
import 'day_record.dart';

final _dateRe = RegExp(r'^\d{4}-\d{2}-\d{2}$');

bool isIsoDate(String s) {
  if (!_dateRe.hasMatch(s)) return false;
  final d = DateTime.tryParse('${s}T00:00:00Z');
  return d != null && s == d.toIso8601String().substring(0, 10);
}

class HealthStore {
  final Directory root;
  HealthStore(this.root);

  factory HealthStore.at(HealthPaths paths) => HealthStore(paths.dataDir);

  Directory get _days => Directory('${root.path}/days');
  Directory get _evals => Directory('${root.path}/evals');
  File get _state => File('${root.path}/state.json');

  void _ensure() {
    ensurePrivateDir(root);
    if (!_days.existsSync()) _days.createSync();
    if (!_evals.existsSync()) _evals.createSync();
  }

  // ---- days ---------------------------------------------------------------

  /// Every cached date, ascending.
  List<String> dates() {
    if (!_days.existsSync()) return const [];
    final out = <String>[
      for (final f in _days.listSync())
        if (f is File && f.path.endsWith('.json'))
          f.uri.pathSegments.last.replaceAll('.json', ''),
    ].where(isIsoDate).toList()
      ..sort();
    return out;
  }

  DayRecord? day(String date) {
    final f = File('${_days.path}/$date.json');
    if (!f.existsSync()) return null;
    try {
      return DayRecord.fromJson(
          jsonDecode(f.readAsStringSync()) as Map<String, dynamic>);
    } catch (_) {
      return null; // a corrupt file is a missing day, not a crash
    }
  }

  /// Records for [from]..[to] inclusive (either bound optional), ascending.
  List<DayRecord> range({String? from, String? to}) => [
        for (final d in dates())
          if ((from == null || d.compareTo(from) >= 0) &&
              (to == null || d.compareTo(to) <= 0))
            day(d),
      ].whereType<DayRecord>().toList();

  /// Write [records] and mark evaluations from the earliest of them as stale.
  void putDays(List<DayRecord> records) {
    if (records.isEmpty) return;
    _ensure();
    String? earliest;
    for (final r in records) {
      if (!isIsoDate(r.date)) continue;
      writeJsonFile(File('${_days.path}/${r.date}.json'), r.toJson());
      if (earliest == null || r.date.compareTo(earliest) < 0) earliest = r.date;
    }
    if (earliest != null) markDirty(earliest);
  }

  // ---- evaluations --------------------------------------------------------

  Map<String, dynamic>? evaluation(String date) {
    final f = File('${_evals.path}/$date.json');
    if (!f.existsSync()) return null;
    try {
      return jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  void putEvaluations(Map<String, Map<String, dynamic>> byDate) {
    _ensure();
    for (final e in byDate.entries) {
      writeJsonFile(File('${_evals.path}/${e.key}.json'), e.value);
    }
  }

  // ---- state --------------------------------------------------------------

  Map<String, dynamic> state() {
    if (!_state.existsSync()) return {};
    try {
      return jsonDecode(_state.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  void updateState(void Function(Map<String, dynamic> s) change) {
    _ensure();
    final s = state();
    change(s);
    writeJsonFile(_state, s);
  }

  /// Earliest date whose evaluation must be recomputed, or null when every
  /// stored evaluation is current.
  String? get dirtyFrom => state()['dirty_from'] as String?;

  void markDirty(String date) => updateState((s) {
        final cur = s['dirty_from'] as String?;
        if (cur == null || date.compareTo(cur) < 0) s['dirty_from'] = date;
      });

  void markClean() => updateState((s) => s.remove('dirty_from'));
}
