// Pure-Dart parser for Garmin's official Account Data Export ("GDPR export").
//
// Garmin's bulk export ZIP (requested at garmin.com/account/datamanagement)
// contains standardized JSON files covering months and years of history:
//   - `DI_CONNECT/DI-Connect-Aggregator/UDSFile_*.json`  (daily summaries)
//   - `DI_CONNECT/DI-Connect-Wellness/*_sleepData.json`  (nightly sleep)
//   - `DI_CONNECT/DI-Connect-Wellness/*_hrv*.json`       (overnight HRV)
//   - `DI_CONNECT/DI-Connect-Fitness/*_summarizedActivities.json` (workouts)
//
// Pure Dart, zero I/O: callers pass decoded JSON lists (from disk in CLI tools
// or from a ZIP picker on mobile) and receive chronologically sorted, merged
// [GarminDayInput] records ready for `evaluateGarminHistory(...)`.

import 'models.dart';

/// Mutable per-day staging builder used while merging multiple Garmin GDPR
/// export files across months and years.
class _DayAccumulator {
  final String date;
  double? restingHr;
  double? hrvNightlyMs;
  final List<GarminTimedValue> hrv5MinSeries = [];
  final List<GarminTimedValue> hrSeries = [];
  double? respRate;
  double? skinTempDeltaC;
  double? spo2Avg;
  double? stressAvg;
  double? bodyBatteryMin;
  double? bodyBatteryMax;
  int? steps;
  GarminSleepInput? sleep;
  final List<GarminWorkoutInput> workouts = [];

  _DayAccumulator(this.date);

  GarminDayInput build() {
    hrv5MinSeries.sort((a, b) => a.tsMs.compareTo(b.tsMs));
    hrSeries.sort((a, b) => a.tsMs.compareTo(b.tsMs));
    workouts.sort((a, b) => a.startMs.compareTo(b.startMs));
    return GarminDayInput(
      date: date,
      restingHr: restingHr,
      hrvNightlyMs: hrvNightlyMs,
      hrv5MinSeries: List<GarminTimedValue>.unmodifiable(hrv5MinSeries),
      hrSeries: List<GarminTimedValue>.unmodifiable(hrSeries),
      respRate: respRate,
      skinTempDeltaC: skinTempDeltaC,
      spo2Avg: spo2Avg,
      stressAvg: stressAvg,
      bodyBatteryMin: bodyBatteryMin,
      bodyBatteryMax: bodyBatteryMax,
      steps: steps,
      sleep: sleep,
      workouts: List<GarminWorkoutInput>.unmodifiable(workouts),
    );
  }
}

/// Merge decoded Garmin GDPR export payloads into chronologically sorted
/// [GarminDayInput] records.
///
/// Each list may span multiple chunks (e.g. concatenated `UDSFile_*.json`,
/// `*_sleepData.json`, `*_hrv*.json`, `*_summarizedActivities.json`). Missing
/// or null fields stay null; nothing is fabricated.
List<GarminDayInput> parseGarminGdprExport({
  List<Map<String, dynamic>> udsRecords = const [],
  List<Map<String, dynamic>> sleepRecords = const [],
  List<Map<String, dynamic>> hrvRecords = const [],
  List<Map<String, dynamic>> activityRecords = const [],
  bool strictNocturnalOnly = true,
}) {
  final byDate = <String, _DayAccumulator>{};
  _DayAccumulator dayFor(String date) =>
      byDate.putIfAbsent(date, () => _DayAccumulator(date));

  // 1. UDSFile_*.json — Daily Wellness Summaries.
  for (final row in udsRecords) {
    final date = _extractDate(row['calendarDate'] ?? row['date']);
    if (date == null) continue;
    final acc = dayFor(date);

    final rhr = _d(row['restingHeartRate']) ??
        _d(row['currentDayRestingHeartRate']);
    if (rhr != null && rhr > 0) acc.restingHr ??= rhr;

    final steps = _i(row['totalSteps']);
    if (steps != null && steps >= 0) acc.steps ??= steps;

    // Stress is nested under `allDayStress.aggregatorList` in newer UDS files
    // or flat under `averageStressLevel`.
    double? stress = _d(row['averageStressLevel']);
    if (stress == null && row['allDayStress'] is Map) {
      final aggList = (row['allDayStress'] as Map)['aggregatorList'];
      if (aggList is List) {
        for (final item in aggList) {
          if (item is Map && item['type'] == 'TOTAL') {
            stress = _d(item['averageStressLevel']);
            break;
          }
        }
      }
    }
    if (stress != null && stress >= 0) acc.stressAvg ??= stress;

    // Body Battery (flat or nested under `bodyBattery.bodyBatteryStatList`).
    double? bbMin = _d(row['bodyBatteryLowestValue']);
    double? bbMax = _d(row['bodyBatteryHighestValue']);
    if ((bbMin == null || bbMax == null) && row['bodyBattery'] is Map) {
      final stats = (row['bodyBattery'] as Map)['bodyBatteryStatList'];
      if (stats is List) {
        for (final s in stats) {
          if (s is! Map) continue;
          final t = s['bodyBatteryStatType']?.toString();
          final v = _d(s['statsValue']);
          if (t == 'LOWEST' && v != null) bbMin ??= v;
          if (t == 'HIGHEST' && v != null) bbMax ??= v;
        }
      }
    }
    if (bbMin != null) acc.bodyBatteryMin ??= bbMin;
    if (bbMax != null) acc.bodyBatteryMax ??= bbMax;

    final spo2 = _d(row['averageSpo2']) ??
        _d((row['spo2'] is Map ? (row['spo2'] as Map)['averageSpo2'] : null));
    if (spo2 != null && spo2 > 0) acc.spo2Avg ??= spo2;

    final resp = _d(row['avgSleepRespirationValue']) ??
        _d((row['respiration'] is Map
            ? (row['respiration'] as Map)['avgSleepRespirationValue']
            : null));
    if (resp != null && resp > 0) acc.respRate ??= resp;
  }

  // 2. *_sleepData.json — Nightly Sleep & Skin-Temp Deviation.
  for (final row in sleepRecords) {
    final date = _extractDate(row['calendarDate'] ?? row['date']);
    if (date == null) continue;
    final acc = dayFor(date);

    final startMs = _tsMs(row['sleepStartTimestampGMT'], assumeUtc: true);
    final endMs = _tsMs(row['sleepEndTimestampGMT'], assumeUtc: true);
    final localStartMs =
        _tsMs(row['sleepStartTimestampLocal'], assumeUtc: true);
    final localEndMs = _tsMs(row['sleepEndTimestampLocal'], assumeUtc: true);
    var offsetMin = 0;
    if (endMs != null && localEndMs != null) {
      offsetMin = ((localEndMs - endMs) / 60000.0).round();
    } else if (startMs != null && localStartMs != null) {
      offsetMin = ((localStartMs - startMs) / 60000.0).round();
    }
    final deepSec = _i(row['deepSleepSeconds']);
    final lightSec = _i(row['lightSleepSeconds']);
    final remSec = _i(row['remSleepSeconds']);
    final awakeSec = _i(row['awakeSleepSeconds']);
    final totalSec = _i(row['sleepTimeSeconds']) ??
        ((deepSec != null || lightSec != null || remSec != null)
            ? (deepSec ?? 0) + (lightSec ?? 0) + (remSec ?? 0)
            : null);

    final stages = <GarminSleepStage>[];
    final rawLevels = row['sleepLevels'];
    if (rawLevels is List) {
      for (final lvl in rawLevels) {
        if (lvl is! Map) continue;
        final s = _tsMs(lvl['startGMT'], assumeUtc: true);
        final e = _tsMs(lvl['endGMT'], assumeUtc: true);
        final st = GarminSleepStage.normalizeStage(
          lvl['activityLevel'] ?? lvl['stage'],
        );
        if (s != null && e != null && e > s && st != null) {
          stages.add(GarminSleepStage(startMs: s, endMs: e, stage: st));
        }
      }
      stages.sort((a, b) => a.startMs.compareTo(b.startMs));
    }

    final parsedSleep = GarminSleepInput(
      startMs: startMs,
      endMs: endMs,
      stages: stages,
      totalSleepSec: totalSec,
      deepSec: deepSec,
      lightSec: lightSec,
      remSec: remSec,
      awakeSec: awakeSec,
      utcOffsetMinutes: offsetMin,
    );
    // Keep the longest valid sleep session if multiple entries exist for a date.
    final prevSec = acc.sleep?.effectiveSleepSec ?? 0;
    final curSec = parsedSleep.effectiveSleepSec ?? 0;
    if (acc.sleep == null || curSec > prevSec) {
      acc.sleep = parsedSleep;
    }

    final sleepResp = _d(row['averageRespiration']) ??
        _d(row['averageRespirationValue']);
    if (sleepResp != null && sleepResp > 0) acc.respRate = sleepResp;

    final skinTemp = _d(row['avgSkinTempDeviationC']);
    if (skinTemp != null) acc.skinTempDeltaC = skinTemp;

    final sleepSpo2 = _d(row['spo2SleepSummary'] is Map
            ? (row['spo2SleepSummary'] as Map)['averageSPO2']
            : null) ??
        _d(row['averageSpO2Value']);
    if (sleepSpo2 != null && sleepSpo2 > 0) acc.spo2Avg = sleepSpo2;
  }

  // 3. *_hrv*.json — Overnight HRV Status / Readings.
  for (final row in hrvRecords) {
    final summary = row['hrvSummary'] is Map<String, dynamic>
        ? row['hrvSummary'] as Map<String, dynamic>
        : row;
    final date = _extractDate(
      summary['calendarDate'] ?? row['calendarDate'] ?? row['date'],
    );
    if (date == null) continue;
    final acc = dayFor(date);

    final nightly = _d(summary['lastNightAvg']) ??
        _d(summary['lastNight']) ??
        _d(summary['hrvValue']);
    if (nightly != null && nightly > 0) acc.hrvNightlyMs = nightly;

    final readings = row['hrvReadings'];
    if (readings is List) {
      for (final r in readings) {
        if (r is! Map) continue;
        final ts = _tsMs(r['readingTimeGMT'], assumeUtc: true) ??
            _tsMs(r['readingTimeLocal'], assumeUtc: false);
        final val = _d(r['hrvValue']);
        if (ts != null && val != null && val > 0) {
          acc.hrv5MinSeries.add(GarminTimedValue(ts, val));
        }
      }
    }
  }

  // 4. *_summarizedActivities.json — Workouts.
  // Garmin wraps activities either as `[{"summarizedActivitiesExport": [...]}]`
  // or directly as a list of activity objects.
  final flatActivities = <Map<String, dynamic>>[];
  for (final row in activityRecords) {
    final nested = row['summarizedActivitiesExport'];
    if (nested is List) {
      for (final item in nested) {
        if (item is Map<String, dynamic>) flatActivities.add(item);
      }
    } else {
      flatActivities.add(row);
    }
  }

  for (final act in flatActivities) {
    final startMs = _tsMs(act['startTimeGmt'], assumeUtc: true) ??
        _tsMs(act['beginTimestamp'], assumeUtc: true) ??
        _tsMs(act['startTimeLocal'], assumeUtc: false);
    if (startMs == null) continue;
    // Prefer local activity date from `startTimeLocal` so workouts just after
    // local midnight (e.g. 00:30 CEST) land on the local calendar day.
    final localDate = _extractDate(act['startTimeLocal']);
    final dt = DateTime.fromMillisecondsSinceEpoch(startMs, isUtc: true);
    final date = localDate ??
        '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';

    // Duration in Garmin summarizedActivities is in milliseconds (or seconds
    // if < 100000 for typical workouts — check field `elapsedDuration` too).
    final rawDur = _d(act['duration']) ?? _d(act['elapsedDuration']) ?? 0.0;
    final durMs = rawDur > 86400 ? rawDur.round() : (rawDur * 1000.0).round();
    final endMs = startMs + (durMs > 0 ? durMs : 0);

    final sport = (act['activityType'] ?? act['sportType'] ?? 'other').toString();
    final distCmOrM = _d(act['distance']);
    // Garmin summarizedActivities stores distance in cm and calories in kcal
    // (sometimes already meters in API payloads; preserve as-is if small).
    final distM = distCmOrM == null
        ? null
        : (distCmOrM > 100000 ? distCmOrM / 100.0 : distCmOrM);

    dayFor(date).workouts.add(GarminWorkoutInput(
      id: act['activityId']?.toString(),
      sport: sport,
      startMs: startMs,
      endMs: endMs,
      garminCaloriesKcal: _d(act['calories']),
      distanceMeters: distM,
      avgHr: _d(act['avgHr']) ?? _d(act['averageHR']),
      maxHr: _d(act['maxHr']) ?? _d(act['maxHR']),
    ));
  }

  if (strictNocturnalOnly) {
    for (final acc in byDate.values) {
      final hasSleep = (acc.sleep?.effectiveSleepSec ?? 0) >= 1800;
      if (!hasSleep) {
        acc.restingHr = null;
        acc.respRate = null;
      }
    }
  }

  final sortedDates = byDate.keys.toList()..sort();
  return [for (final d in sortedDates) byDate[d]!.build()];
}

String? _extractDate(Object? raw) {
  if (raw == null) return null;
  final s = raw.toString().trim();
  if (s.length >= 10 && RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(s)) {
    return s.substring(0, 10);
  }
  return null;
}

double? _d(Object? v) {
  if (v is num) {
    final d = v.toDouble();
    return d.isFinite ? d : null;
  }
  if (v is String) {
    final d = double.tryParse(v);
    return (d != null && d.isFinite) ? d : null;
  }
  return null;
}

int? _i(Object? v) {
  if (v is int) return v;
  if (v is num) return v.isFinite ? v.round() : null;
  if (v is String) return int.tryParse(v);
  return null;
}

int? _tsMs(Object? v, {bool assumeUtc = true}) {
  if (v == null) return null;
  if (v is num) {
    if (!v.isFinite) return null;
    final n = v.round();
    return n < 100000000000 ? n * 1000 : n;
  }
  if (v is String) {
    final s = v.trim();
    final asInt = int.tryParse(s);
    if (asInt != null) {
      return asInt < 100000000000 ? asInt * 1000 : asInt;
    }
    final hasTz = RegExp(r'(Z|[+-]\d{2}:?\d{2})$', caseSensitive: false)
        .hasMatch(s);
    final candidate = (assumeUtc && !hasTz) ? '${s}Z' : s;
    final dt = DateTime.tryParse(candidate) ?? DateTime.tryParse('${s}Z');
    return dt?.millisecondsSinceEpoch;
  }
  return null;
}
