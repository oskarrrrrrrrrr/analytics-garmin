// Stanford COVID-19 wearables (Mishra et al. 2020) → per-night resting HR.
//
// Input: the unpacked `COVID-19-Wearables/` directory with per-participant
// Fitbit CSVs (`<ID>[_n]_hr[_longterm].csv`, `..._steps[_longterm].csv`,
// `<ID>_sleep.csv`). All timestamps are naive local times, handled as plain
// minute numbers so DST never enters.
//
// Nightly resting HR = median heart rate over the minutes the sleep log marks
// as asleep (light/deep/rem/asleep). Nights without a sleep log fall back to
// the 00:00–06:00 window, keeping only samples with no steps in that minute or
// the 10 minutes before. A night belongs to the day it ends on.
//
// Files are untrusted data: they are only parsed, never executed.

import 'dart:io';
import 'dart:typed_data';

import 'model.dart';

const int minSleepSamples = 60;
const int minLowStepSamples = 60;

class NightRow {
  final String participant;
  final int day;
  final double rhr;
  final String source; // 'sleep' | 'lowstep'
  final int samples;
  const NightRow(this.participant, this.day, this.rhr, this.source, this.samples);
}

final _fileRe = RegExp(
    r'^([A-Z0-9]{7})(?:_\d+)?_(hr|steps|sleep)(?:_longterm)?\.csv$');

/// Groups the CSV files of [dir] by participant id.
Map<String, Map<String, List<File>>> groupFiles(Directory dir) {
  final out = <String, Map<String, List<File>>>{};
  for (final e in dir.listSync()) {
    if (e is! File) continue;
    final m = _fileRe.firstMatch(e.uri.pathSegments.last);
    if (m == null) continue;
    out
        .putIfAbsent(m.group(1)!, () => {})
        .putIfAbsent(m.group(2)!, () => [])
        .add(e);
  }
  return out;
}

int _digits(Uint8List b, int at, int n) {
  var v = 0;
  for (var i = 0; i < n; i++) {
    v = v * 10 + (b[at + i] - 48);
  }
  return v;
}

/// Calls [onRow] for each data row as (epoch minute, raw bytes, field start
/// offsets). Expected layout: `"user","YYYY-MM-DD HH:MM:SS",value[,...]`.
void _scan(File f, void Function(int minute, Uint8List b, List<int> fields) onRow) {
  final b = f.readAsBytesSync();
  var i = 0;
  final n = b.length;
  // Skip header.
  while (i < n && b[i] != 10) {
    i++;
  }
  i++;
  final fields = <int>[];
  var dayCacheKey = -1;
  var dayCache = 0;
  while (i < n) {
    final lineStart = i;
    var lineEnd = i;
    while (lineEnd < n && b[lineEnd] != 10) {
      lineEnd++;
    }
    i = lineEnd + 1;
    // Field starts after each comma (quotes stripped by the consumers).
    fields.clear();
    fields.add(lineStart);
    for (var k = lineStart; k < lineEnd; k++) {
      if (b[k] == 44) fields.add(k + 1);
    }
    if (fields.length < 3) continue;
    var t = fields[1];
    if (b[t] == 34) t++;
    if (t + 16 > lineEnd) continue;
    final ymd = _digits(b, t, 4) * 10000 +
        _digits(b, t + 5, 2) * 100 +
        _digits(b, t + 8, 2);
    if (ymd != dayCacheKey) {
      dayCacheKey = ymd;
      dayCache = dayNumber(ymd ~/ 10000, (ymd ~/ 100) % 100, ymd % 100);
    }
    final minute =
        dayCache * 1440 + _digits(b, t + 11, 2) * 60 + _digits(b, t + 14, 2);
    onRow(minute, b, fields);
  }
}

double? _num(Uint8List b, int start) {
  var s = start;
  if (s < b.length && b[s] == 34) s++;
  var e = s;
  while (e < b.length && b[e] != 44 && b[e] != 10 && b[e] != 13 && b[e] != 34) {
    e++;
  }
  if (e == s) return null;
  return double.tryParse(String.fromCharCodes(b, s, e));
}

String _str(Uint8List b, int start) {
  var s = start;
  if (s < b.length && b[s] == 34) s++;
  var e = s;
  while (e < b.length && b[e] != 44 && b[e] != 10 && b[e] != 13 && b[e] != 34) {
    e++;
  }
  return String.fromCharCodes(b, s, e);
}

const _asleep = {'light', 'deep', 'rem', 'asleep', 'restless'};

int _nightOf(int minute) => (minute + 720) ~/ 1440;

/// Extracts nightly resting HR for one participant.
List<NightRow> extractParticipant(String id, Map<String, List<File>> files) {
  final asleep = <int>{};
  for (final f in files['sleep'] ?? const <File>[]) {
    _scan(f, (minute, b, fields) {
      final dur = _num(b, fields[2]);
      final stage = _str(b, fields[3]).toLowerCase();
      if (dur == null || !_asleep.contains(stage)) return;
      final mins = (dur / 60).round();
      for (var k = 0; k < mins; k++) {
        asleep.add(minute + k);
      }
    });
  }
  final stepping = <int>{};
  for (final f in files['steps'] ?? const <File>[]) {
    _scan(f, (minute, b, fields) {
      final tod = minute % 1440;
      if (tod >= 360 && tod < 1430) return;
      final s = _num(b, fields[2]);
      if (s != null && s > 0) stepping.add(minute);
    });
  }
  final sleepHr = <int, List<double>>{};
  final lowHr = <int, List<double>>{};
  for (final f in files['hr'] ?? const <File>[]) {
    _scan(f, (minute, b, fields) {
      final hr = _num(b, fields[2]);
      if (hr == null || hr < 25 || hr > 220) return;
      if (asleep.contains(minute)) {
        sleepHr.putIfAbsent(_nightOf(minute), () => []).add(hr);
        return;
      }
      if (minute % 1440 >= 360) return;
      for (var k = 0; k <= 10; k++) {
        if (stepping.contains(minute - k)) return;
      }
      lowHr.putIfAbsent(_nightOf(minute), () => []).add(hr);
    });
  }
  final days = {...sleepHr.keys, ...lowHr.keys}.toList()..sort();
  final rows = <NightRow>[];
  for (final d in days) {
    final s = sleepHr[d];
    if (s != null && s.length >= minSleepSamples) {
      rows.add(NightRow(id, d, _median(s), 'sleep', s.length));
      continue;
    }
    final l = lowHr[d];
    if (l != null && l.length >= minLowStepSamples) {
      rows.add(NightRow(id, d, _median(l), 'lowstep', l.length));
    }
  }
  return rows;
}

double _median(List<double> xs) {
  xs.sort();
  final n = xs.length;
  return n.isOdd ? xs[n ~/ 2] : (xs[n ~/ 2 - 1] + xs[n ~/ 2]) / 2;
}

void writeNights(File out, List<NightRow> rows) {
  final sb = StringBuffer('participant,night,rhr,source,samples\n');
  for (final r in rows) {
    sb.writeln('${r.participant},${dayToIso(r.day)},'
        '${r.rhr.toStringAsFixed(2)},${r.source},${r.samples}');
  }
  out.writeAsStringSync(sb.toString());
}

Map<String, List<NightlyFeatures>> readNights(File f) {
  final out = <String, List<NightlyFeatures>>{};
  final lines = f.readAsLinesSync();
  for (final line in lines.skip(1)) {
    final c = line.split(',');
    if (c.length < 3) continue;
    out.putIfAbsent(c[0], () => []).add(NightlyFeatures(
        day: parseIsoDay(c[1]), restingHr: double.tryParse(c[2])));
  }
  for (final l in out.values) {
    l.sort((a, b) => a.day.compareTo(b.day));
  }
  return out;
}

/// Labels CSV (from prepare_labels.py): participant,category,kind,date.
///
/// Onsets per participant: symptom / sick-start dates, falling back to the
/// diagnosis date; dates within [mergeDays] of each other are one episode
/// (earliest date wins). Returns participant → onsets (empty list = labelled
/// ill but no usable date).
Map<String, List<int>> readLabels(File f, {int mergeDays = 14}) {
  final sym = <String, List<int>>{};
  final diag = <String, List<int>>{};
  final seen = <String>{};
  for (final line in f.readAsLinesSync().skip(1)) {
    final c = line.split(',');
    if (c.length < 4) continue;
    seen.add(c[0]);
    if (c[3].isEmpty) continue;
    final d = parseIsoDay(c[3]);
    (c[2] == 'diagnosis' ? diag : sym).putIfAbsent(c[0], () => []).add(d);
  }
  final out = <String, List<int>>{};
  for (final id in seen) {
    final dates = [...?sym[id]];
    for (final d in diag[id] ?? const <int>[]) {
      if (!dates.any((s) => (s - d).abs() <= mergeDays)) dates.add(d);
    }
    dates.sort();
    final merged = <int>[];
    for (final d in dates) {
      if (merged.isEmpty || d - merged.last > mergeDays) merged.add(d);
    }
    out[id] = merged;
  }
  return out;
}

/// Builds participants from nights + labels. Nights from onset to onset+14
/// are flagged sick (what a user would log), so they never enter a baseline.
List<Participant> buildParticipants(
  Map<String, List<NightlyFeatures>> nights,
  Map<String, List<int>> labels, {
  int sickDays = 14,
}) {
  final out = <Participant>[];
  final ids = nights.keys.toList()..sort();
  for (final id in ids) {
    final onsets = labels[id] ?? const <int>[];
    final flagged = [
      for (final n in nights[id]!)
        n.withSick(onsets.any((o) => n.day >= o && n.day <= o + sickDays)),
    ];
    out.add(Participant(
      id: id,
      nights: flagged,
      onsets: onsets,
      healthy: !labels.containsKey(id),
    ));
  }
  return out;
}
