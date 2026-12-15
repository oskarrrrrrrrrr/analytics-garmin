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
  final Map<int, double> hrv5MinByTs = {};
  final Map<int, double> hrByTs = {};
  double? respRate;
  double? skinTempDeltaC;
  double? spo2Avg;
  /// UDS `averageSpo2`: a daily value that may include daytime readings.
  /// Only used as a fallback when `strictNocturnalOnly` is false.
  double? udsSpo2Avg;
  double? garminSleepScore;
  double? stressAvg;
  double? bodyBatteryMin;
  double? bodyBatteryMax;
  int? steps;
  GarminHrvDetails? hrvDetails;
  GarminSleepDetails? sleepDetails;
  GarminDailyDetails? dailyDetails;
  GarminSleepInput? sleep;
  final List<GarminSleepInput> naps = [];
  final List<GarminWorkoutInput> workouts = [];
  final Set<String> seenWorkoutIds = {};

  _DayAccumulator(this.date);

  GarminDayInput build() {
    final hrvSeries = <GarminTimedValue>[
      for (final e in hrv5MinByTs.entries) GarminTimedValue(e.key, e.value),
    ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));
    final hrSeries = <GarminTimedValue>[
      for (final e in hrByTs.entries) GarminTimedValue(e.key, e.value),
    ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));
    workouts.sort((a, b) => a.startMs.compareTo(b.startMs));
    return GarminDayInput(
      date: date,
      restingHr: restingHr,
      hrvNightlyMs: hrvNightlyMs,
      hrv5MinSeries: List<GarminTimedValue>.unmodifiable(hrvSeries),
      hrSeries: List<GarminTimedValue>.unmodifiable(hrSeries),
      respRate: respRate,
      skinTempDeltaC: skinTempDeltaC,
      spo2Avg: spo2Avg,
      garminSleepScore: garminSleepScore,
      stressAvg: stressAvg,
      bodyBatteryMin: bodyBatteryMin,
      bodyBatteryMax: bodyBatteryMax,
      steps: steps,
      hrvDetails: hrvDetails,
      sleepDetails: sleepDetails,
      dailyDetails: dailyDetails,
      sleep: sleep,
      naps: List<GarminSleepInput>.unmodifiable(naps),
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

    final rhr = _inRange(
      _d(row['restingHeartRate']) ?? _d(row['currentDayRestingHeartRate']),
      25.0,
      160.0,
    );
    if (rhr != null) acc.restingHr ??= rhr;

    final steps = _i(row['totalSteps']);
    if (steps != null && steps >= 0 && steps <= 250000) acc.steps ??= steps;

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
    stress = _inRange(stress, 0.0, 100.0);
    if (stress != null) acc.stressAvg ??= stress;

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
    bbMin = _inRange(bbMin, 0.0, 100.0);
    bbMax = _inRange(bbMax, 0.0, 100.0);
    if (bbMin != null) acc.bodyBatteryMin ??= bbMin;
    if (bbMax != null) acc.bodyBatteryMax ??= bbMax;

    final spo2 = _inRange(
      _d(row['averageSpo2']) ??
          _d((row['spo2'] is Map ? (row['spo2'] as Map)['averageSpo2'] : null)),
      50.0,
      100.0,
    );
    if (spo2 != null) acc.udsSpo2Avg ??= spo2;

    final resp = _inRange(
      _d(row['avgSleepRespirationValue']) ??
          _d((row['respiration'] is Map
              ? (row['respiration'] as Map)['avgSleepRespirationValue']
              : null)),
      4.0,
      60.0,
    );
    if (resp != null) acc.respRate ??= resp;

    final daily = GarminDailyDetails.fromGarminJson(row);
    if (daily != null) {
      acc.dailyDetails = acc.dailyDetails?.mergedWith(daily) ?? daily;
    }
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
      final candidate = ((localEndMs - endMs) / 60000.0).round();
      if (candidate >= -720 && candidate <= 840) offsetMin = candidate;
    } else if (startMs != null && localStartMs != null) {
      final candidate = ((localStartMs - startMs) / 60000.0).round();
      if (candidate >= -720 && candidate <= 840) offsetMin = candidate;
    }
    final deepSec = _nonNegInt(_i(row['deepSleepSeconds']));
    final lightSec = _nonNegInt(_i(row['lightSleepSeconds']));
    final remSec = _nonNegInt(_i(row['remSleepSeconds']));
    final awakeSec = _nonNegInt(_i(row['awakeSleepSeconds']));
    final totalSec = _nonNegInt(_i(row['sleepTimeSeconds'])) ??
        ((deepSec != null || lightSec != null || remSec != null)
            ? (deepSec ?? 0) + (lightSec ?? 0) + (remSec ?? 0)
            : null);

    final stagesByStart = <int, GarminSleepStage>{};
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
          stagesByStart[s] = GarminSleepStage(startMs: s, endMs: e, stage: st);
        }
      }
    }
    final stages = stagesByStart.values.toList()
      ..sort((a, b) => a.startMs.compareTo(b.startMs));

    final parsedSleep = GarminSleepInput(
      startMs: startMs,
      endMs: (startMs != null && endMs != null && endMs > startMs) ? endMs : null,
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
      // Sleep details belong to the chosen (longest) session only; a shorter
      // session never fills gaps.
      acc.sleepDetails = GarminSleepDetails.fromGarminJson(row);

      // Score and nightly vitals likewise come from the chosen session, so a
      // short fragment listed after the main sleep cannot overwrite them.
      final sleepScores = row['sleepScores'];
      if (sleepScores is Map) {
        final overall = sleepScores['overall'];
        final gScore = _inRange(
          overall is Map
              ? _d(overall['value'])
              : _d(sleepScores['overallScore']),
          0.0,
          100.0,
        );
        if (gScore != null) acc.garminSleepScore = gScore;
      }

      final sleepResp = _inRange(
        _d(row['averageRespiration']) ?? _d(row['averageRespirationValue']),
        4.0,
        60.0,
      );
      if (sleepResp != null) acc.respRate = sleepResp;

      final skinTemp = _inRange(_d(row['avgSkinTempDeviationC']), -5.0, 5.0);
      if (skinTemp != null) acc.skinTempDeltaC = skinTemp;

      final sleepSpo2 = _inRange(
        _d(row['spo2SleepSummary'] is Map
                ? (row['spo2SleepSummary'] as Map)['averageSPO2']
                : null) ??
            _d(row['averageSpO2Value']),
        50.0,
        100.0,
      );
      if (sleepSpo2 != null) acc.spo2Avg = sleepSpo2;
    }

    final napSec = _i(row['napTimeSeconds']);
    if (napSec != null && napSec > 0 && napSec <= 43200 && acc.naps.isEmpty) {
      acc.naps.add(GarminSleepInput(totalSleepSec: napSec));
    }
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

    final nightly = _inRange(
      _d(summary['lastNightAvg']) ??
          _d(summary['lastNight']) ??
          _d(summary['hrvValue']),
      1.0,
      350.0,
    );
    if (nightly != null) acc.hrvNightlyMs = nightly;

    final hrvDetails = GarminHrvDetails.fromGarminJson(summary);
    if (hrvDetails != null) {
      acc.hrvDetails = hrvDetails.mergedWith(acc.hrvDetails);
    }

    final readings = row['hrvReadings'];
    if (readings is List) {
      for (final r in readings) {
        if (r is! Map) continue;
        // `readingTimeLocal` is a zone-less wall clock: read it as UTC and
        // apply the night's offset, never the host zone.
        final localTs = _tsMs(r['readingTimeLocal'], assumeUtc: true);
        final ts = _tsMs(r['readingTimeGMT'], assumeUtc: true) ??
            (localTs == null
                ? null
                : localTs - (acc.sleep?.utcOffsetMinutes ?? 0) * 60000);
        final val = _inRange(_d(r['hrvValue']), 1.0, 350.0);
        if (ts != null && val != null) {
          acc.hrv5MinByTs[ts] = val;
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
    // Prefer local activity date from `startTimeLocal` so workouts just after
    // local midnight (e.g. 00:30 CEST) land on the local calendar day.
    // The GDPR export stores `startTimeLocal` as epoch millis of the local
    // wall clock, so read those as UTC to get the local calendar date.
    final rawLocal = act['startTimeLocal'];
    final localDate =
        rawLocal is num ? _wallClockDate(rawLocal) : _extractDate(rawLocal);
    // Without a GMT start, convert the zone-less local wall clock with the
    // offset of that day's night (0 if unknown), never the host zone.
    final localWallMs = _tsMs(rawLocal, assumeUtc: true);
    final startMs = _tsMs(act['startTimeGmt'], assumeUtc: true) ??
        _tsMs(act['beginTimestamp'], assumeUtc: true) ??
        (localWallMs == null
            ? null
            : localWallMs -
                (byDate[localDate]?.sleep?.utcOffsetMinutes ?? 0) * 60000);
    if (startMs == null) continue;
    final dt = DateTime.fromMillisecondsSinceEpoch(startMs, isUtc: true);
    final date = localDate ?? _ymd(dt);

    // Duration in Garmin GDPR `summarizedActivities` is milliseconds
    // (camelCase `startTimeGmt` schema); Connect API / `durationInSeconds` uses
    // seconds. Handle both cleanly without ever producing negative durations.
    final explicitSec = _d(act['durationInSeconds']);
    final int durMs;
    if (explicitSec != null && explicitSec >= 0) {
      durMs = (explicitSec * 1000.0).round();
    } else {
      final rawDur = _d(act['duration']) ?? _d(act['elapsedDuration']) ?? 0.0;
      if (rawDur <= 0) {
        durMs = 0;
      } else if (act.containsKey('startTimeGmt') || rawDur > 86400) {
        durMs = rawDur.round();
      } else {
        durMs = (rawDur * 1000.0).round();
      }
    }
    final endMs = startMs + durMs;

    final rawSport = (act['activityType'] ?? act['sportType'] ?? 'other')
        .toString()
        .trim();
    final sport = rawSport.isEmpty ? 'other' : rawSport;
    // Garmin GDPR summarizedActivities (camelCase `startTimeGmt` schema)
    // stores distance in cm; Connect-style payloads already use meters.
    final gdprUnits = act.containsKey('startTimeGmt');
    final rawDist = _d(act['distance']);
    final distM = _inRange(
      rawDist == null ? null : (gdprUnits ? rawDist / 100.0 : rawDist),
      0.0,
      500000.0,
    );

    final extras = parseGarminActivityExtras(act, gdprUnits: gdprUnits);
    final actId = act['activityId']?.toString();
    final acc = dayFor(date);
    if (actId != null && actId.isNotEmpty) {
      if (!acc.seenWorkoutIds.add(actId)) continue;
    }

    acc.workouts.add(GarminWorkoutInput(
      id: actId,
      sport: sport,
      startMs: startMs,
      endMs: endMs,
      garminCaloriesKcal: _inRange(_d(act['calories']), 0.0, 20000.0),
      distanceMeters: distM,
      avgHr: _inRange(_d(act['avgHr']) ?? _d(act['averageHR']), 25.0, 240.0),
      maxHr: _inRange(_d(act['maxHr']) ?? _d(act['maxHR']), 25.0, 240.0),
      activityName: extras.activityName,
      elevationGainM: extras.elevationGainM,
      averageSpeedMps: extras.averageSpeedMps,
      aerobicTrainingEffect: extras.aerobicTrainingEffect,
      anaerobicTrainingEffect: extras.anaerobicTrainingEffect,
      vo2MaxValue: extras.vo2MaxValue,
    ));
  }

  // SpO2: the sleep value wins; the daily UDS value is only a fallback when
  // daytime values are explicitly allowed.
  if (!strictNocturnalOnly) {
    for (final acc in byDate.values) {
      acc.spo2Avg ??= acc.udsSpo2Avg;
    }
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

String _ymd(DateTime dt) => '${dt.year.toString().padLeft(4, '0')}-'
    '${dt.month.toString().padLeft(2, '0')}-'
    '${dt.day.toString().padLeft(2, '0')}';

/// Calendar date of epoch millis that encode a local wall-clock time (GDPR
/// `startTimeLocal`), independent of the host time zone.
String? _wallClockDate(num ms) {
  if (!ms.isFinite || ms.abs() > 8.64e15) return null;
  final dt = DateTime.fromMillisecondsSinceEpoch(ms.toInt(), isUtc: true);
  if (dt.year < 1970 || dt.year > 2100) return null;
  return _ymd(dt);
}

String? _extractDate(Object? raw) {
  if (raw == null) return null;
  final s = raw.toString().trim();
  if (s.length < 10 || !RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(s)) return null;
  final cand = s.substring(0, 10);
  final dt = DateTime.tryParse(cand);
  if (dt == null || dt.year < 1970 || dt.year > 2100) return null;
  // Reject overflowed dates like 2026-02-31 that DateTime.tryParse rolls over.
  final roundTrip = '${dt.year.toString().padLeft(4, '0')}-'
      '${dt.month.toString().padLeft(2, '0')}-'
      '${dt.day.toString().padLeft(2, '0')}';
  return roundTrip == cand ? cand : null;
}

double? _inRange(double? v, double min, double max) =>
    (v != null && v.isFinite && v >= min && v <= max) ? v : null;

int? _nonNegInt(int? v) => (v != null && v >= 0) ? v : null;

double? _d(Object? v) {
  if (v is num) {
    final d = v.toDouble();
    return d.isFinite ? d : null;
  }
  if (v is String) {
    final d = double.tryParse(v.trim());
    return (d != null && d.isFinite) ? d : null;
  }
  return null;
}

int? _i(Object? v) {
  if (v is int) return v;
  if (v is num) return v.isFinite ? v.round() : null;
  if (v is String) {
    final s = v.trim();
    final direct = int.tryParse(s);
    if (direct != null) return direct;
    final asDouble = double.tryParse(s);
    return (asDouble != null && asDouble.isFinite) ? asDouble.round() : null;
  }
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
