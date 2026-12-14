// CLI replay harness for real Garmin data (GDPR export, Garmin Connect JSON
// dumps, or Intervals.icu wellness exports).
//
// Usage:
//   dart run tool/garmin_replay.dart --gdpr /path/to/garmin-export \
//     [--sex male|female] [--max-hr 190] [--age 30] [--weight 75] [--height 180] \
//     [--out report.json] [--coach-out coach_export.json]
//
//   dart run tool/garmin_replay.dart --connect-dir /path/to/connect-days-json ...
//   dart run tool/garmin_replay.dart --intervals /path/to/wellness.json ...
//
// Runs the full `openstrap_analytics/garmin.dart` pipeline (daily/intraday,
// multi-month & yearly rollups, long-term sleep, changepoints, Coach SQL view
// export) and prints a concise diagnostic summary.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:openstrap_analytics/garmin.dart';
import 'package:openstrap_analytics/onehz.dart' show Sex;

void main(List<String> args) {
  final opts = _parseArgs(args);
  if (opts['bench'] != null) {
    final benchDays = int.tryParse(opts['bench']!) ?? 365;
    _runBenchmark(benchDays.clamp(30, 3650));
    return;
  }
  if (opts['help'] == 'true' ||
      (opts['gdpr'] == null &&
          opts['connect-dir'] == null &&
          opts['intervals'] == null)) {
    _printUsage();
    exit(opts['help'] == 'true' ? 0 : 2);
  }

  final profile = GarminProfile(
    sex: (opts['sex'] ?? 'male').toLowerCase() == 'female'
        ? Sex.female
        : Sex.male,
    maxHr: double.tryParse(opts['max-hr'] ?? ''),
    age: double.tryParse(opts['age'] ?? ''),
    weightKg: double.tryParse(opts['weight'] ?? ''),
    heightCm: double.tryParse(opts['height'] ?? ''),
  );

  final List<GarminDayInput> days;
  if (opts['gdpr'] != null) {
    days = _loadGdprDirectory(opts['gdpr']!);
  } else if (opts['connect-dir'] != null) {
    days = _loadConnectDirectory(opts['connect-dir']!);
  } else {
    days = _loadIntervalsJson(opts['intervals']!);
  }

  if (days.isEmpty) {
    stderr.writeln('No Garmin day records found in the supplied input.');
    exit(1);
  }

  final report = evaluateGarminHistory(days, profile: profile);
  final todaySnap = evaluateGarminToday(
    days.last,
    baselines: report.baselinesBeforeLastDay,
    profile: profile,
  );

  _printReport(days, report, todaySnap);

  if (opts['out'] != null) {
    File(opts['out']!).writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert({
        'report': report.toJson(),
        'latest_intraday': todaySnap.toJson(),
      }),
    );
    stdout.writeln('\nWrote full report JSON -> ${opts['out']}');
  }

  if (opts['coach-out'] != null) {
    final coachExport = exportGarminHistoryForCoach(
      rawDays: days,
      report: report,
      updatedAtEpochSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    File(opts['coach-out']!).writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(coachExport.toJson()),
    );
    stdout.writeln('Wrote Coach SQL view export -> ${opts['coach-out']}');
  }
}

List<GarminDayInput> _loadGdprDirectory(String dirPath) {
  final dir = Directory(dirPath);
  if (!dir.existsSync()) {
    stderr.writeln('Directory not found: $dirPath');
    exit(1);
  }
  final uds = <Map<String, dynamic>>[];
  final sleep = <Map<String, dynamic>>[];
  final hrv = <Map<String, dynamic>>[];
  final acts = <Map<String, dynamic>>[];

  for (final entity in dir.listSync(recursive: true)) {
    if (entity is! File || !entity.path.toLowerCase().endsWith('.json')) {
      continue;
    }
    final name = entity.uri.pathSegments.last.toLowerCase();
    List<Map<String, dynamic>>? target;
    if (name.startsWith('udsfile')) {
      target = uds;
    } else if (name.contains('sleepdata')) {
      target = sleep;
    } else if (name.contains('hrv')) {
      target = hrv;
    } else if (name.contains('summarizedactivities')) {
      target = acts;
    }
    if (target == null) continue;

    try {
      final decoded = jsonDecode(entity.readAsStringSync());
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map<String, dynamic>) target.add(item);
        }
      } else if (decoded is Map<String, dynamic>) {
        target.add(decoded);
      }
    } catch (e) {
      stderr.writeln('Skipping unreadable JSON ${entity.path}: $e');
    }
  }

  stdout.writeln(
    'Loaded GDPR JSON: ${uds.length} UDS, ${sleep.length} sleep, '
    '${hrv.length} HRV, ${acts.length} activity blocks.',
  );
  return parseGarminGdprExport(
    udsRecords: uds,
    sleepRecords: sleep,
    hrvRecords: hrv,
    activityRecords: acts,
  );
}

/// Load per-day Garmin Connect JSON files (`YYYY-MM-DD.json`), each containing
/// optional `{summary, heartRates, hrv, sleep, respiration, workouts}`.
List<GarminDayInput> _loadConnectDirectory(String dirPath) {
  final dir = Directory(dirPath);
  if (!dir.existsSync()) {
    stderr.writeln('Directory not found: $dirPath');
    exit(1);
  }
  final out = <GarminDayInput>[];
  for (final entity in dir.listSync()) {
    if (entity is! File || !entity.path.toLowerCase().endsWith('.json')) {
      continue;
    }
    final name = entity.uri.pathSegments.last;
    if (name.startsWith('_')) continue;
    final match = RegExp(r'(\d{4}-\d{2}-\d{2})').firstMatch(name);
    final decoded = jsonDecode(entity.readAsStringSync());
    if (decoded is! Map<String, dynamic>) continue;
    final date = (decoded['date'] ?? match?.group(1))?.toString();
    if (date == null) continue;

    final parsedWorkouts = <GarminWorkoutInput>[];
    final rawWorkouts = decoded['workouts'];
    if (rawWorkouts is List) {
      for (final w in rawWorkouts) {
        if (w is! Map<String, dynamic>) continue;
        final beginMs = (w['beginTimestamp'] is num)
            ? (w['beginTimestamp'] as num).round()
            : (DateTime.tryParse('${w['startTimeGMT'] ?? ''}Z')
                    ?.millisecondsSinceEpoch ??
                0);
        final durSec = (w['duration'] is num)
            ? (w['duration'] as num).toDouble()
            : 0.0;
        final endMs = beginMs + (durSec * 1000.0).round();
        final hrSeries = <GarminTimedValue>[];
        final rawHr = w['hrSeries'];
        if (rawHr is List) {
          for (final row in rawHr) {
            if (row is List && row.length >= 2 && row[0] is num && row[1] is num) {
              final bpm = (row[1] as num).toDouble();
              if (bpm > 0) {
                hrSeries.add(GarminTimedValue((row[0] as num).round(), bpm));
              }
            }
          }
        }
        parsedWorkouts.add(GarminWorkoutInput(
          id: w['id']?.toString(),
          sport: (w['sport'] ?? 'other').toString(),
          startMs: beginMs,
          endMs: endMs,
          hrSeries: hrSeries,
          garminCaloriesKcal:
              w['calories'] is num ? (w['calories'] as num).toDouble() : null,
          distanceMeters:
              w['distance'] is num ? (w['distance'] as num).toDouble() : null,
          avgHr:
              w['averageHR'] is num ? (w['averageHR'] as num).toDouble() : null,
          maxHr: w['maxHR'] is num ? (w['maxHR'] as num).toDouble() : null,
        ));
      }
    }

    out.add(GarminDayInput.fromGarminConnectJson(
      date: date,
      summary: decoded['summary'] as Map<String, dynamic>?,
      heartRates: decoded['heartRates'] as Map<String, dynamic>?,
      hrv: decoded['hrv'] as Map<String, dynamic>?,
      sleep: decoded['sleep'] as Map<String, dynamic>?,
      respiration: decoded['respiration'] as Map<String, dynamic>?,
      workouts: parsedWorkouts,
    ));
  }
  out.sort((a, b) => a.date.compareTo(b.date));
  return out;
}

List<GarminDayInput> _loadIntervalsJson(String filePath) {
  final file = File(filePath);
  if (!file.existsSync()) {
    stderr.writeln('File not found: $filePath');
    exit(1);
  }
  final decoded = jsonDecode(file.readAsStringSync());
  final list = decoded is List ? decoded : [decoded];
  final out = <GarminDayInput>[];
  for (final item in list) {
    if (item is Map<String, dynamic>) {
      final d = GarminDayInput.fromIntervalsIcuJson(item);
      if (d.date.isNotEmpty) out.add(d);
    }
  }
  out.sort((a, b) => a.date.compareTo(b.date));
  return out;
}

void _printReport(
  List<GarminDayInput> days,
  GarminHistoryReport report,
  GarminIntradaySnapshot today,
) {
  final rhrN = days.where((d) => d.restingHr != null).length;
  final hrvN =
      days.where((d) => d.hrvNightlyMs != null || d.hrv5MinSeries.isNotEmpty).length;
  final sleepN = days.where((d) => d.sleep?.effectiveSleepSec != null).length;
  final hrStreamN = days.where((d) => d.hrSeries.isNotEmpty).length;
  final tempN = days
      .where((d) => d.skinTempDeltaC != null || d.skinTempSeriesC.isNotEmpty)
      .length;
  final workoutsN = days.fold<int>(0, (s, d) => s + d.workouts.length);

  stdout.writeln('\n=== GARMIN ANALYTICS REPLAY ===');
  stdout.writeln('Range   : ${days.first.date} .. ${days.last.date} (${days.length} days)');
  stdout.writeln(
    'Coverage: RHR=$rhrN, HRV=$hrvN, Sleep=$sleepN, HR-stream=$hrStreamN, '
    'SkinTemp=$tempN, Workouts=$workoutsN',
  );

  stdout.writeln('\n--- Latest Day (${today.date}) ---');
  stdout.writeln(
    'Readiness : ${today.readiness.value != null ? '${today.readiness.value!.score.toStringAsFixed(1)}/100' : '— (${today.readiness.note})'}',
  );
  if (today.readiness.drivers != null && today.readiness.drivers!.isNotEmpty) {
    final ds = today.readiness.drivers!
        .map((d) => '${d.label}: ${d.contribution >= 0 ? '+' : ''}${d.contribution.toStringAsFixed(2)}')
        .join(', ');
    stdout.writeln('  Drivers : $ds');
  }
  stdout.writeln(
    'HRV / RHR : ${today.rmssd?.toStringAsFixed(1) ?? '—'} ms  |  ${today.rhr?.toStringAsFixed(1) ?? '—'} bpm',
  );
  stdout.writeln(
    'Strain    : ${today.strainScore.value != null ? '${today.strainScore.value!.toStringAsFixed(2)}/21' : '— (${today.strainScore.note})'}'
    '${today.strainTarget.value != null ? '  (Target: ${today.strainTarget.value!.targetMin.toStringAsFixed(0)}–${today.strainTarget.value!.targetMax.toStringAsFixed(0)} ${today.strainTarget.value!.band})' : ''}',
  );
  if (today.trainingLoad.value != null) {
    final l = today.trainingLoad.value!;
    stdout.writeln(
      'Load      : CTL=${l.ctl.toStringAsFixed(1)}, ATL=${l.atl.toStringAsFixed(1)}, TSB=${l.tsb.toStringAsFixed(1)}',
    );
  }
  if (today.sleep.value != null) {
    final s = today.sleep.value!;
    stdout.writeln(
      'Sleep     : ${(s.tstS / 3600.0).toStringAsFixed(2)} h (Eff ${(s.efficiency * 100).toStringAsFixed(0)}%, Deep ${s.deepMin.toStringAsFixed(0)}m, REM ${s.remMin.toStringAsFixed(0)}m)',
    );
  }
  if (today.energy != null) {
    stdout.writeln(
      'Energy    : ${today.energy!.totalKcal.toStringAsFixed(0)} kcal (Active ${today.energy!.activeKcal.toStringAsFixed(0)} + Basal ${today.energy!.basalKcal.toStringAsFixed(0)})',
    );
  }

  stdout.writeln('\n--- Long-Term Sleep ---');
  stdout.writeln(
    'SRI       : ${report.sleepLongTerm.sri.value?.sri.toStringAsFixed(1) ?? '—'}',
  );
  stdout.writeln(
    'Jetlag    : ${report.sleepLongTerm.socialJetlag.value != null ? '${report.sleepLongTerm.socialJetlag.value!.sjlHours.toStringAsFixed(2)} h' : '—'}',
  );
  stdout.writeln(
    'Chronotype: ${report.sleepLongTerm.chronotype.value?.typeLabel ?? '—'}',
  );

  stdout.writeln('\n--- Yearly Rollups ---');
  for (final y in report.yearlySummaries) {
    stdout.writeln(
      '  ${y.period}: ${y.daysObserved} d | '
      'HRV med ${y.hrvMs?.median.toStringAsFixed(1) ?? '—'} ms | '
      'RHR med ${y.rhrBpm?.median.toStringAsFixed(1) ?? '—'} bpm | '
      'Sleep med ${y.sleepHours?.median.toStringAsFixed(2) ?? '—'} h | '
      'Readiness med ${y.readinessScore?.median.toStringAsFixed(1) ?? '—'} | '
      'Workouts ${y.workoutCount}',
    );
  }

  stdout.writeln('\n--- Recent Monthly Rollups (last 6) ---');
  final recentMonths = report.monthlySummaries.length > 6
      ? report.monthlySummaries.sublist(report.monthlySummaries.length - 6)
      : report.monthlySummaries;
  for (final m in recentMonths) {
    stdout.writeln(
      '  ${m.period}: ${m.daysObserved} d | '
      'HRV ${m.hrvMs?.median.toStringAsFixed(1) ?? '—'} ms | '
      'RHR ${m.rhrBpm?.median.toStringAsFixed(1) ?? '—'} bpm | '
      'Sleep ${m.sleepHours?.median.toStringAsFixed(2) ?? '—'} h | '
      'Readiness ${m.readinessScore?.median.toStringAsFixed(1) ?? '—'} | '
      'Workouts ${m.workoutCount}',
    );
  }
}

Map<String, String> _parseArgs(List<String> args) {
  final out = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a == '--help' || a == '-h') {
      out['help'] = 'true';
    } else if (a.startsWith('--') && i + 1 < args.length) {
      out[a.substring(2)] = args[++i];
    }
  }
  return out;
}

void _runBenchmark(int numDays) {
  const profile = GarminProfile(
    sex: Sex.male,
    maxHr: 192,
    age: 28,
    weightKg: 78,
    heightCm: 182,
  );
  final start = DateTime.utc(2024, 1, 1);
  final days = <GarminDayInput>[];
  for (var i = 0; i < numDays; i++) {
    // Include realistic 3-day wear gap every 90 days.
    if (i % 90 >= 87) continue;
    final dt = start.add(Duration(days: i));
    final dateStr =
        '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
    final phase = math.sin(i * 0.25);
    final sleepStart =
        DateTime.utc(dt.year, dt.month, dt.day).subtract(const Duration(hours: 1));
    final sleepStartMs = sleepStart.millisecondsSinceEpoch;
    final sleepEndMs = sleepStartMs + 27000 * 1000;
    final hrSeries = <GarminTimedValue>[
      for (var m = 0; m < 450; m += 2)
        GarminTimedValue(sleepStartMs + m * 60000, 52.0 + phase * 2.0),
      for (var m = 0; m < 720; m += 2)
        GarminTimedValue(sleepEndMs + m * 60000, 76.0 + (m % 8)),
    ];
    days.add(GarminDayInput(
      date: dateStr,
      restingHr: 52.0 + phase * 2.0,
      hrvNightlyMs: 65.0 - phase * 7.0,
      hrSeries: hrSeries,
      respRate: 14.0 + phase * 0.4,
      steps: 9000 + (i % 5) * 1200,
      sleep: GarminSleepInput(
        startMs: sleepStartMs,
        endMs: sleepEndMs,
        deepSec: 5400,
        lightSec: 15600,
        remSec: 6000,
        awakeSec: 1200,
        utcOffsetMinutes: dt.month >= 4 && dt.month <= 10 ? 120 : 60,
      ),
    ));
  }

  final rssBefore = ProcessInfo.currentRss;
  final sw = Stopwatch()..start();
  final report = evaluateGarminHistory(days, profile: profile);
  final historyMs = sw.elapsedMilliseconds;

  sw.reset();
  final todaySnap = evaluateGarminToday(
    days.last,
    baselines: report.baselinesBeforeLastDay,
    profile: profile,
  );
  final todayMs = sw.elapsedMilliseconds;
  final rssAfter = ProcessInfo.currentRss;

  stdout.writeln('=== GARMIN ANALYTICS BENCHMARK ($numDays calendar days -> ${days.length} observed) ===');
  stdout.writeln('evaluateGarminHistory : ${historyMs} ms');
  stdout.writeln('evaluateGarminToday   : ${todayMs} ms');
  stdout.writeln(
    'Rollups               : ${report.monthlySummaries.length} months, '
    '${report.yearlySummaries.length} years | '
    'latest readiness=${todaySnap.readiness.value?.score.toStringAsFixed(1) ?? '—'}',
  );
  stdout.writeln(
    'Process RSS           : ${(rssBefore / 1048576).toStringAsFixed(1)} MB -> '
    '${(rssAfter / 1048576).toStringAsFixed(1)} MB '
    '(+${((rssAfter - rssBefore) / 1048576).toStringAsFixed(1)} MB)',
  );
}

void _printUsage() {
  stdout.writeln(
    'Usage:\n'
    '  dart run tool/garmin_replay.dart --gdpr <export-dir> [options]\n'
    '  dart run tool/garmin_replay.dart --connect-dir <json-dir> [options]\n'
    '  dart run tool/garmin_replay.dart --intervals <wellness.json> [options]\n'
    '  dart run tool/garmin_replay.dart --bench <days>   Synthetic perf check (e.g. 365 or 1095)\n\n'
    'Options:\n'
    '  --sex male|female   Biological sex for Banister TRIMP / Keytel\n'
    '  --max-hr <bpm>      Manual HRmax (else Tanaka from --age)\n'
    '  --age <years>       Age in years\n'
    '  --weight <kg>       Weight in kg (for Keytel calories)\n'
    '  --height <cm>       Height in cm (for Mifflin-St Jeor BMR)\n'
    '  --out <path.json>   Write full daily/monthly/yearly JSON report\n'
    '  --coach-out <path>  Write ChatGPT-Coach SQL view rows JSON\n',
  );
}
