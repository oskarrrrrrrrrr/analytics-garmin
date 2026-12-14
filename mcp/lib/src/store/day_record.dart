// One cached day: the analytics input plus a few Garmin-native values the
// analytics model does not carry (HRV status, current Body Battery, ...).
//
// The cache stores the parsed [GarminDayInput], not the raw Garmin payloads:
// both sources (Garmin Connect sync and the GDPR ZIP) end up in the same
// shape, and the parsed form is a fraction of the raw size.

import 'package:openstrap_analytics/garmin.dart';

const int dayRecordSchema = 1;

class DayRecord {
  final GarminDayInput input;

  /// Garmin's own values, flat and small. Keys are listed in
  /// [extractGarminExtras]; anything absent is simply missing.
  final Map<String, Object?> extras;

  /// `garmin_connect` or `gdpr_zip`.
  final String source;
  final int fetchedAtMs;

  const DayRecord({
    required this.input,
    this.extras = const {},
    required this.source,
    required this.fetchedAtMs,
  });

  String get date => input.date;

  Map<String, Object?> toJson() => {
        'schema': dayRecordSchema,
        'source': source,
        'fetched_at_ms': fetchedAtMs,
        'extras': extras,
        'input': dayInputToJson(input),
      };

  static DayRecord fromJson(Map<String, dynamic> j) => DayRecord(
        input: dayInputFromJson(j['input'] as Map<String, dynamic>),
        extras: Map<String, Object?>.from(j['extras'] as Map? ?? const {}),
        source: j['source'] as String? ?? 'unknown',
        fetchedAtMs: (j['fetched_at_ms'] as num?)?.toInt() ?? 0,
      );
}

// ---------------------------------------------------------------------------
// GarminDayInput <-> JSON. Lossless for every field the server fills in
// (RR series from chest straps are not produced by either source and are
// dropped).

List<List<num>> _series(List<GarminTimedValue> xs) => [
      for (final x in xs) [x.tsMs, x.value],
    ];

List<GarminTimedValue> _seriesFrom(Object? raw) => [
      if (raw is List)
        for (final row in raw)
          if (row is List && row.length >= 2 && row[0] is num && row[1] is num)
            GarminTimedValue((row[0] as num).toInt(), (row[1] as num).toDouble()),
    ];

Map<String, Object?> _sleepToJson(GarminSleepInput s) => {
      'start_ms': s.startMs,
      'end_ms': s.endMs,
      'stages': [
        for (final st in s.stages) [st.startMs, st.endMs, st.stage],
      ],
      'total_sleep_sec': s.totalSleepSec,
      'deep_sec': s.deepSec,
      'light_sec': s.lightSec,
      'rem_sec': s.remSec,
      'awake_sec': s.awakeSec,
      'utc_offset_min': s.utcOffsetMinutes,
      'is_free_night': s.isFreeNight,
    };

GarminSleepInput _sleepFromJson(Map<String, dynamic> j) => GarminSleepInput(
      startMs: _int(j['start_ms']),
      endMs: _int(j['end_ms']),
      stages: [
        if (j['stages'] is List)
          for (final s in j['stages'] as List)
            if (s is List && s.length >= 3)
              GarminSleepStage(
                startMs: (s[0] as num).toInt(),
                endMs: (s[1] as num).toInt(),
                stage: s[2] as String,
              ),
      ],
      totalSleepSec: _int(j['total_sleep_sec']),
      deepSec: _int(j['deep_sec']),
      lightSec: _int(j['light_sec']),
      remSec: _int(j['rem_sec']),
      awakeSec: _int(j['awake_sec']),
      utcOffsetMinutes: _int(j['utc_offset_min']) ?? 0,
      isFreeNight: j['is_free_night'] as bool?,
    );

/// Deliberately leaves out `activityName`: Garmin names activities after the
/// place ("<City> Running"), so the name would leak where the user lives. It
/// is never cached, so no tool can return it.
Map<String, Object?> workoutToJson(GarminWorkoutInput w) => {
      'id': w.id,
      'sport': w.sport,
      'start_ms': w.startMs,
      'end_ms': w.endMs,
      'hr': _series(w.hrSeries),
      'recovery_hr': _series(w.recoveryHrTail),
      'kcal': w.garminCaloriesKcal,
      'distance_m': w.distanceMeters,
      'avg_hr': w.avgHr,
      'max_hr': w.maxHr,
    };

GarminWorkoutInput workoutFromJson(Map<String, dynamic> j) =>
    GarminWorkoutInput(
      id: j['id'] as String?,
      sport: j['sport'] as String? ?? 'other',
      startMs: _int(j['start_ms']) ?? 0,
      endMs: _int(j['end_ms']) ?? 0,
      hrSeries: _seriesFrom(j['hr']),
      recoveryHrTail: _seriesFrom(j['recovery_hr']),
      garminCaloriesKcal: _dbl(j['kcal']),
      distanceMeters: _dbl(j['distance_m']),
      avgHr: _dbl(j['avg_hr']),
      maxHr: _dbl(j['max_hr']),
    );

Map<String, Object?> dayInputToJson(GarminDayInput d) => {
      'date': d.date,
      'resting_hr': d.restingHr,
      'hrv_nightly_ms': d.hrvNightlyMs,
      'hrv_5min': _series(d.hrv5MinSeries),
      'hr': _series(d.hrSeries),
      'resp_rate': d.respRate,
      'skin_temp_delta_c': d.skinTempDeltaC,
      'skin_temp_c': _series(d.skinTempSeriesC),
      'spo2_avg': d.spo2Avg,
      'garmin_sleep_score': d.garminSleepScore,
      'garmin_sleep_need_min': d.garminSleepNeedMin,
      'garmin_training_readiness': d.garminTrainingReadiness,
      'stress_avg': d.stressAvg,
      'body_battery_min': d.bodyBatteryMin,
      'body_battery_max': d.bodyBatteryMax,
      'steps': d.steps,
      'sleep': d.sleep == null ? null : _sleepToJson(d.sleep!),
      'naps': [for (final n in d.naps) _sleepToJson(n)],
      'workouts': [for (final w in d.workouts) workoutToJson(w)],
      'luteal_phase': d.lutealPhase,
      'journal_tags': d.journalTags.toList()..sort(),
    };

GarminDayInput dayInputFromJson(Map<String, dynamic> j) => GarminDayInput(
      date: j['date'] as String,
      restingHr: _dbl(j['resting_hr']),
      hrvNightlyMs: _dbl(j['hrv_nightly_ms']),
      hrv5MinSeries: _seriesFrom(j['hrv_5min']),
      hrSeries: _seriesFrom(j['hr']),
      respRate: _dbl(j['resp_rate']),
      skinTempDeltaC: _dbl(j['skin_temp_delta_c']),
      skinTempSeriesC: _seriesFrom(j['skin_temp_c']),
      spo2Avg: _dbl(j['spo2_avg']),
      garminSleepScore: _dbl(j['garmin_sleep_score']),
      garminSleepNeedMin: _dbl(j['garmin_sleep_need_min']),
      garminTrainingReadiness: _dbl(j['garmin_training_readiness']),
      stressAvg: _dbl(j['stress_avg']),
      bodyBatteryMin: _dbl(j['body_battery_min']),
      bodyBatteryMax: _dbl(j['body_battery_max']),
      steps: _int(j['steps']),
      sleep: j['sleep'] is Map<String, dynamic>
          ? _sleepFromJson(j['sleep'] as Map<String, dynamic>)
          : null,
      naps: [
        if (j['naps'] is List)
          for (final n in j['naps'] as List)
            if (n is Map<String, dynamic>) _sleepFromJson(n),
      ],
      workouts: [
        if (j['workouts'] is List)
          for (final w in j['workouts'] as List)
            if (w is Map<String, dynamic>) workoutFromJson(w),
      ],
      lutealPhase: j['luteal_phase'] as bool?,
      journalTags: {
        if (j['journal_tags'] is List)
          for (final t in j['journal_tags'] as List)
            if (t is String) t,
      },
    );

// ---------------------------------------------------------------------------
// Garmin-native extras from the raw Connect payloads.

/// Pick the handful of Garmin's own values worth showing next to the
/// OpenStrap evaluation. Everything is optional; nothing is defaulted.
Map<String, Object?> extractGarminExtras({
  Map<String, dynamic>? summary,
  Map<String, dynamic>? hrv,
  Map<String, dynamic>? sleep,
  Map<String, dynamic>? trainingReadiness,
}) {
  final out = <String, Object?>{};
  void put(String key, Object? v) {
    if (v == null) return;
    if (v is num && !v.isFinite) return;
    if (v is String && v.isEmpty) return;
    out[key] = v;
  }

  final hs = hrv?['hrvSummary'] is Map ? hrv!['hrvSummary'] as Map : null;
  put('hrv_status', hs?['status']?.toString());
  put('hrv_weekly_avg_ms', _dbl(hs?['weeklyAvg']));
  put('hrv_last_night_avg_ms', _dbl(hs?['lastNightAvg']));
  final base = hs?['baseline'] is Map ? hs!['baseline'] as Map : null;
  put('hrv_baseline_low_ms', _dbl(base?['balancedLow']));
  put('hrv_baseline_high_ms', _dbl(base?['balancedUpper']));

  put('body_battery_now', _dbl(summary?['bodyBatteryMostRecentValue']));
  put('body_battery_at_wake', _dbl(summary?['bodyBatteryAtWakeTime']));
  put('body_battery_charged', _dbl(summary?['bodyBatteryChargedValue']));
  put('body_battery_drained', _dbl(summary?['bodyBatteryDrainedValue']));
  put('stress_max', _dbl(summary?['maxStressLevel']));
  put('stress_qualifier', summary?['stressQualifier']?.toString());
  put('kcal_total', _dbl(summary?['totalKilocalories']));
  put('kcal_active', _dbl(summary?['activeKilocalories']));
  put('distance_m', _dbl(summary?['totalDistanceMeters']));
  put('intensity_min_moderate', _dbl(summary?['moderateIntensityMinutes']));
  put('intensity_min_vigorous', _dbl(summary?['vigorousIntensityMinutes']));
  put('hr_min', _dbl(summary?['minHeartRate']));
  put('hr_max', _dbl(summary?['maxHeartRate']));

  final dto = sleep?['dailySleepDTO'] is Map
      ? sleep!['dailySleepDTO'] as Map
      : null;
  final scores = dto?['sleepScores'] is Map ? dto!['sleepScores'] as Map : null;
  final overall = scores?['overall'] is Map ? scores!['overall'] as Map : null;
  put('sleep_score_qualifier', overall?['qualifierKey']?.toString());
  put('sleep_stress_avg', _dbl(dto?['avgSleepStress']));
  put('sleep_body_battery_change', _dbl(sleep?['bodyBatteryChange']));

  put('training_readiness_level', trainingReadiness?['level']?.toString());
  put('training_readiness_feedback',
      trainingReadiness?['feedbackShort']?.toString());
  return out;
}

double? _dbl(Object? v) {
  if (v is num) return v.isFinite ? v.toDouble() : null;
  if (v is String) {
    final d = double.tryParse(v.trim());
    return (d != null && d.isFinite) ? d : null;
  }
  return null;
}

int? _int(Object? v) {
  if (v is int) return v;
  if (v is num) return v.isFinite ? v.round() : null;
  if (v is String) return int.tryParse(v.trim());
  return null;
}
