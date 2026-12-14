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

import 'metrics.dart' show illnessAfter;
import 'model.dart';

/// Minimum DISTINCT minutes with heart-rate data for a night to count
/// (about one hour). Counted in minutes, not samples, because Fitbit writes
/// one sample per minute in the short-term export but one every 5–15 s in
/// the long-term export.
const int minSleepMinutes = 60;
const int minLowStepMinutes = 60;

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
/// Calls [onRow] with the row's epoch SECOND (naive local time).
void _scan(File f, void Function(int second, Uint8List b, List<int> fields) onRow) {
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
    if (t + 19 > lineEnd) continue;
    final ymd = _digits(b, t, 4) * 10000 +
        _digits(b, t + 5, 2) * 100 +
        _digits(b, t + 8, 2);
    if (ymd != dayCacheKey) {
      dayCacheKey = ymd;
      dayCache = dayNumber(ymd ~/ 10000, (ymd ~/ 100) % 100, ymd % 100);
    }
    final second = dayCache * 86400 +
        _digits(b, t + 11, 2) * 3600 +
        _digits(b, t + 14, 2) * 60 +
        _digits(b, t + 17, 2);
    onRow(second, b, fields);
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
///
/// A participant can have several HR files that overlap in time
/// (`<ID>_hr.csv`, `<ID>_hr_longterm.csv`, `<ID>_1_hr.csv`, ...). Samples are
/// deduplicated by timestamp (epoch second; first file wins), then averaged
/// per minute, so every minute weighs the same whatever the sampling rate.
/// The nightly value is the median of those per-minute means, and the
/// minimum is counted in distinct minutes.
List<NightRow> extractParticipant(String id, Map<String, List<File>> files) {
  final asleep = <int>{};
  for (final f in files['sleep'] ?? const <File>[]) {
    _scan(f, (second, b, fields) {
      final dur = _num(b, fields[2]);
      final stage = _str(b, fields[3]).toLowerCase();
      if (dur == null || !_asleep.contains(stage)) return;
      final minute = second ~/ 60;
      final mins = (dur / 60).round();
      for (var k = 0; k < mins; k++) {
        asleep.add(minute + k);
      }
    });
  }
  final stepping = <int>{};
  for (final f in files['steps'] ?? const <File>[]) {
    _scan(f, (second, b, fields) {
      final minute = second ~/ 60;
      final tod = minute % 1440;
      if (tod >= 360 && tod < 1430) return;
      final s = _num(b, fields[2]);
      if (s != null && s > 0) stepping.add(minute);
    });
  }
  // night → minute → [sum, count]
  final sleepHr = <int, Map<int, List<double>>>{};
  final lowHr = <int, Map<int, List<double>>>{};
  final seen = <int>{};
  final hrFiles = [...?files['hr']]..sort((a, b) => a.path.compareTo(b.path));
  for (final f in hrFiles) {
    _scan(f, (second, b, fields) {
      final hr = _num(b, fields[2]);
      if (hr == null || hr < 25 || hr > 220) return;
      final minute = second ~/ 60;
      Map<int, Map<int, List<double>>> target;
      if (asleep.contains(minute)) {
        target = sleepHr;
      } else {
        if (minute % 1440 >= 360) return;
        for (var k = 0; k <= 10; k++) {
          if (stepping.contains(minute - k)) return;
        }
        target = lowHr;
      }
      if (!seen.add(second)) return; // same timestamp from an overlapping file
      final acc = target
          .putIfAbsent(_nightOf(minute), () => {})
          .putIfAbsent(minute, () => [0, 0]);
      acc[0] += hr;
      acc[1] += 1;
    });
  }
  List<double> perMinute(Map<int, List<double>> m) =>
      [for (final a in m.values) a[0] / a[1]];
  final days = {...sleepHr.keys, ...lowHr.keys}.toList()..sort();
  final rows = <NightRow>[];
  for (final d in days) {
    final s = sleepHr[d];
    if (s != null && s.length >= minSleepMinutes) {
      rows.add(NightRow(id, d, _median(perMinute(s)), 'sleep', s.length));
      continue;
    }
    final l = lowHr[d];
    if (l != null && l.length >= minLowStepMinutes) {
      rows.add(NightRow(id, d, _median(perMinute(l)), 'lowstep', l.length));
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
  final sb = StringBuffer('participant,night,rhr,source,minutes\n');
  for (final r in rows) {
    sb.writeln('${r.participant},${dayToIso(r.day)},'
        '${r.rhr.toStringAsFixed(2)},${r.source},${r.samples}');
  }
  out.writeAsStringSync(sb.toString());
}

Map<String, List<NightlyFeatures>> readNights(File f) {
  final out = <String, List<NightlyFeatures>>{};
  final lines = f.readAsLinesSync();
  final seen = <String>{};
  for (final line in lines.skip(1)) {
    final c = line.split(',');
    if (c.length < 3) continue;
    final day = parseIsoDay(c[1]);
    if (!seen.add('${c[0]}|$day')) {
      throw FormatException(
          'duplicate night ${c[1]} for one participant in ${f.path}');
    }
    out.putIfAbsent(c[0], () => []).add(
        NightlyFeatures(day: day, restingHr: double.tryParse(c[2])));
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

/// Builds participants from nights + labels. Nights from onset to
/// onset + [sickDays] are flagged sick (what a user would log), so they never
/// enter a baseline. [sickDays] defaults to the end of the false-alarm
/// exclusion window (+21), so the baseline and the metrics agree on when an
/// illness is over. The pre-onset part of that window (−7..−1) is NOT flagged:
/// a user cannot know yet, and flagging it would leak the label into the
/// baseline of the very nights we score for early detection.
List<Participant> buildParticipants(
  Map<String, List<NightlyFeatures>> nights,
  Map<String, List<int>> labels, {
  int sickDays = illnessAfter,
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
