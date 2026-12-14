// Optional Garmin detail fields that OpenStrap does not compute itself but
// carries through unchanged (HRV status, sleep vitals and sub-scores, daily
// Body Battery / stress / intensity data).
//
// Both import routes (Garmin Connect JSON via `GarminDayInput.fromGarminConnectJson`
// and the GDPR export via `parseGarminGdprExport`) use the same
// `fromGarminJson` factories below, so they deliver identical fields.
//
// HONESTY: every field is nullable. A missing or implausible value stays null;
// nothing is defaulted. A whole group is null when none of its fields is set.

/// Canonical Garmin HRV status labels (lowercase), as reported by
/// `hrvSummary.status` (`BALANCED`, `UNBALANCED`, `LOW`, `POOR`).
const List<String> kGarminHrvStatuses = [
  'balanced',
  'unbalanced',
  'low',
  'poor'
];

/// Garmin's overnight HRV status block (`hrvSummary`).
class GarminHrvDetails {
  /// `'balanced' | 'unbalanced' | 'low' | 'poor'`; null for `NONE` / unknown.
  final String? status;

  /// Seven-day average of nightly HRV in ms (`hrvSummary.weeklyAvg`).
  final double? weeklyAvgMs;

  /// Highest 5-minute HRV of last night in ms (`hrvSummary.lastNight5MinHigh`).
  final double? lastNight5MinHighMs;

  /// Upper edge of Garmin's "low" band in ms (`baseline.lowUpper`).
  final double? baselineLowUpperMs;

  /// Lower edge of Garmin's "balanced" band in ms (`baseline.balancedLow`).
  final double? baselineBalancedLowMs;

  /// Upper edge of Garmin's "balanced" band in ms (`baseline.balancedUpper`).
  final double? baselineBalancedUpperMs;

  const GarminHrvDetails({
    this.status,
    this.weeklyAvgMs,
    this.lastNight5MinHighMs,
    this.baselineLowUpperMs,
    this.baselineBalancedLowMs,
    this.baselineBalancedUpperMs,
  });

  bool get isEmpty =>
      status == null &&
      weeklyAvgMs == null &&
      lastNight5MinHighMs == null &&
      baselineLowUpperMs == null &&
      baselineBalancedLowMs == null &&
      baselineBalancedUpperMs == null;

  /// Ordinal code for numeric stores: poor=0, low=1, unbalanced=2, balanced=3.
  int? get statusCode => switch (status) {
        'poor' => 0,
        'low' => 1,
        'unbalanced' => 2,
        'balanced' => 3,
        _ => null,
      };

  /// Normalise a raw Garmin status (`BALANCED`, `Unbalanced`, ...).
  static String? normalizeStatus(Object? raw) {
    if (raw == null) return null;
    final s = raw.toString().trim().toLowerCase();
    return kGarminHrvStatuses.contains(s) ? s : null;
  }

  /// Parse Garmin's `hrvSummary` object (or a payload that wraps it under
  /// `hrvSummary`). Returns null when nothing usable is present.
  static GarminHrvDetails? fromGarminJson(Map? json) {
    if (json == null) return null;
    final m = json['hrvSummary'] is Map ? json['hrvSummary'] as Map : json;
    final base = m['baseline'] is Map ? m['baseline'] as Map : const {};
    final d = GarminHrvDetails(
      status: normalizeStatus(m['status'] ?? m['hrvStatus']),
      weeklyAvgMs: _hrvMs(m['weeklyAvg'] ?? m['weeklyAverage']),
      lastNight5MinHighMs: _hrvMs(m['lastNight5MinHigh']),
      baselineLowUpperMs: _hrvMs(base['lowUpper'] ?? m['baselineLowUpper']),
      baselineBalancedLowMs:
          _hrvMs(base['balancedLow'] ?? m['baselineBalancedLow']),
      baselineBalancedUpperMs:
          _hrvMs(base['balancedUpper'] ?? m['baselineBalancedUpper']),
    );
    return d.isEmpty ? null : d;
  }

  /// Field-wise merge: values of `this` win, gaps are filled from [other].
  GarminHrvDetails mergedWith(GarminHrvDetails? other) => other == null
      ? this
      : GarminHrvDetails(
          status: status ?? other.status,
          weeklyAvgMs: weeklyAvgMs ?? other.weeklyAvgMs,
          lastNight5MinHighMs: lastNight5MinHighMs ?? other.lastNight5MinHighMs,
          baselineLowUpperMs: baselineLowUpperMs ?? other.baselineLowUpperMs,
          baselineBalancedLowMs:
              baselineBalancedLowMs ?? other.baselineBalancedLowMs,
          baselineBalancedUpperMs:
              baselineBalancedUpperMs ?? other.baselineBalancedUpperMs,
        );

  /// Numeric rows for the coach `v_metric` view (absent values omitted).
  Map<String, double> toCoachMetrics() => _compact({
        'garmin_hrv_status': statusCode?.toDouble(),
        'hrv_weekly_avg': weeklyAvgMs,
        'hrv_last_night_5min_high': lastNight5MinHighMs,
        'hrv_baseline_low_upper': baselineLowUpperMs,
        'hrv_baseline_balanced_low': baselineBalancedLowMs,
        'hrv_baseline_balanced_upper': baselineBalancedUpperMs,
      });

  /// Persistence form (snake_case keys, absent values omitted).
  Map<String, dynamic> toJson() => {
        if (status != null) 'status': status,
        ..._compact({
          'weekly_avg_ms': weeklyAvgMs,
          'last_night_5min_high_ms': lastNight5MinHighMs,
          'baseline_low_upper_ms': baselineLowUpperMs,
          'baseline_balanced_low_ms': baselineBalancedLowMs,
          'baseline_balanced_upper_ms': baselineBalancedUpperMs,
        }),
      };

  /// Inverse of [toJson].
  static GarminHrvDetails? fromJson(Map? json) {
    if (json == null) return null;
    final d = GarminHrvDetails(
      status: normalizeStatus(json['status']),
      weeklyAvgMs: _hrvMs(json['weekly_avg_ms']),
      lastNight5MinHighMs: _hrvMs(json['last_night_5min_high_ms']),
      baselineLowUpperMs: _hrvMs(json['baseline_low_upper_ms']),
      baselineBalancedLowMs: _hrvMs(json['baseline_balanced_low_ms']),
      baselineBalancedUpperMs: _hrvMs(json['baseline_balanced_upper_ms']),
    );
    return d.isEmpty ? null : d;
  }
}

/// Garmin's numeric sleep sub-scores (0..100) plus per-component qualifiers.
///
/// The GDPR export carries numeric scores (`sleepScores.durationScore`,
/// `qualityScore`, ...). Garmin Connect's `dailySleepDTO.sleepScores` mostly
/// carries `{qualifierKey: 'GOOD'}` blocks per component; those land in
/// [qualifiers] and a numeric `value` is used only where a score key has one.
class GarminSleepSubScores {
  final double? duration;
  final double? quality;
  final double? recovery;
  final double? rem;
  final double? deep;
  final double? light;
  final double? awakeningsCount;
  final double? awakeTime;
  final double? restfulness;
  final double? interruptions;
  final double? stress;

  /// Component → Garmin qualifier (`EXCELLENT | GOOD | FAIR | POOR`), e.g.
  /// `{'totalDuration': 'GOOD', 'stress': 'FAIR'}`. Empty when absent.
  final Map<String, String> qualifiers;

  const GarminSleepSubScores({
    this.duration,
    this.quality,
    this.recovery,
    this.rem,
    this.deep,
    this.light,
    this.awakeningsCount,
    this.awakeTime,
    this.restfulness,
    this.interruptions,
    this.stress,
    this.qualifiers = const {},
  });

  Map<String, double?> get _scores => {
        'duration': duration,
        'quality': quality,
        'recovery': recovery,
        'rem': rem,
        'deep': deep,
        'light': light,
        'awakenings_count': awakeningsCount,
        'awake_time': awakeTime,
        'restfulness': restfulness,
        'interruptions': interruptions,
        'stress': stress,
      };

  bool get isEmpty =>
      _scores.values.every((v) => v == null) && qualifiers.isEmpty;

  /// Candidate Garmin keys per score (GDPR names first, Connect-style next).
  static const Map<String, List<String>> _keys = {
    'duration': ['durationScore', 'totalDuration', 'duration'],
    'quality': ['qualityScore', 'quality'],
    'recovery': ['recoveryScore', 'recovery'],
    'rem': ['remScore', 'rem'],
    'deep': ['deepScore', 'deep'],
    'light': ['lightScore', 'light'],
    'awakenings_count': ['awakeningsCountScore'],
    'awake_time': ['awakeTimeScore', 'awakeTime'],
    'restfulness': ['restfulnessScore', 'restfulness'],
    'interruptions': ['interruptionsScore', 'interruptions'],
    'stress': ['stressScore', 'stress'],
  };

  static GarminSleepSubScores? fromGarminJson(Map? json) {
    if (json == null) return null;
    double? pick(String name) {
      for (final k in _keys[name]!) {
        final raw = json[k];
        // Connect nests `{value, qualifierKey}`; only a `value` that is a
        // score is used (percentage/count components use other keys).
        final r = raw is Map ? null : _score(raw);
        if (r != null) return r;
      }
      return null;
    }

    final qualifiers = <String, String>{};
    json.forEach((k, v) {
      if (k is String && k != 'overall' && v is Map) {
        final q = v['qualifierKey'];
        if (q is String && q.trim().isNotEmpty) qualifiers[k] = q.trim();
      }
    });
    final s = GarminSleepSubScores(
      duration: pick('duration'),
      quality: pick('quality'),
      recovery: pick('recovery'),
      rem: pick('rem'),
      deep: pick('deep'),
      light: pick('light'),
      awakeningsCount: pick('awakenings_count'),
      awakeTime: pick('awake_time'),
      restfulness: pick('restfulness'),
      interruptions: pick('interruptions'),
      stress: pick('stress'),
      qualifiers: Map.unmodifiable(qualifiers),
    );
    return s.isEmpty ? null : s;
  }

  GarminSleepSubScores mergedWith(GarminSleepSubScores? o) => o == null
      ? this
      : GarminSleepSubScores(
          duration: duration ?? o.duration,
          quality: quality ?? o.quality,
          recovery: recovery ?? o.recovery,
          rem: rem ?? o.rem,
          deep: deep ?? o.deep,
          light: light ?? o.light,
          awakeningsCount: awakeningsCount ?? o.awakeningsCount,
          awakeTime: awakeTime ?? o.awakeTime,
          restfulness: restfulness ?? o.restfulness,
          interruptions: interruptions ?? o.interruptions,
          stress: stress ?? o.stress,
          qualifiers: Map.unmodifiable({...o.qualifiers, ...qualifiers}),
        );

  Map<String, double> toCoachMetrics() => _compact({
        for (final e in _scores.entries) 'garmin_sleep_${e.key}_score': e.value,
      });

  Map<String, dynamic> toJson() => {
        ..._compact(_scores),
        if (qualifiers.isNotEmpty) 'qualifiers': Map.of(qualifiers),
      };

  static GarminSleepSubScores? fromJson(Map? json) {
    if (json == null) return null;
    final q = json['qualifiers'];
    final s = GarminSleepSubScores(
      duration: _score(json['duration']),
      quality: _score(json['quality']),
      recovery: _score(json['recovery']),
      rem: _score(json['rem']),
      deep: _score(json['deep']),
      light: _score(json['light']),
      awakeningsCount: _score(json['awakenings_count']),
      awakeTime: _score(json['awake_time']),
      restfulness: _score(json['restfulness']),
      interruptions: _score(json['interruptions']),
      stress: _score(json['stress']),
      qualifiers: q is Map
          ? Map.unmodifiable({
              for (final e in q.entries)
                if (e.key is String && e.value is String) e.key: e.value,
            })
          : const {},
    );
    return s.isEmpty ? null : s;
  }
}

/// Overnight vitals and sleep extras from Garmin's sleep payload
/// (`dailySleepDTO` in Garmin Connect, one `*_sleepData.json` row in GDPR).
///
/// Values that already live on `GarminDayInput` (average respiration
/// `respRate`, average SpO2 `spo2Avg`, skin-temp deviation `skinTempDeltaC`)
/// are deliberately NOT repeated here, so old-shaped days produce no block.
class GarminSleepDetails {
  /// Lowest / highest respiration during sleep, breaths/min
  /// (`lowestRespirationValue`, `highestRespirationValue`; GDPR
  /// `lowestRespiration`, `highestRespiration`).
  final double? respRateLowest;
  final double? respRateHighest;

  /// Lowest sleep SpO2 in % (`lowestSpO2Value`; GDPR
  /// `spo2SleepSummary.lowestSPO2`).
  final double? spo2Lowest;

  /// Average stress during sleep, 0..100 (`avgSleepStress`).
  final double? avgSleepStress;

  /// Number of restless moments (`restlessMomentsCount`).
  final int? restlessMomentsCount;

  /// Body Battery change over the sleep window, in points
  /// (`bodyBatteryChange`, DTO or wrapper). Usually positive (charge); it can
  /// be negative after a poor night. Unlike `GarminDailyDetails`'
  /// all-day `bodyBatteryCharged`, this covers the sleep window only.
  final double? bodyBatteryChange;

  /// Garmin sleep sub-scores, null when the payload carries none.
  final GarminSleepSubScores? subScores;

  const GarminSleepDetails({
    this.respRateLowest,
    this.respRateHighest,
    this.spo2Lowest,
    this.avgSleepStress,
    this.restlessMomentsCount,
    this.bodyBatteryChange,
    this.subScores,
  });

  bool get isEmpty =>
      respRateLowest == null &&
      respRateHighest == null &&
      spo2Lowest == null &&
      avgSleepStress == null &&
      restlessMomentsCount == null &&
      bodyBatteryChange == null &&
      (subScores?.isEmpty ?? true);

  /// Parse a Garmin sleep DTO (or a payload wrapping it under
  /// `dailySleepDTO`). Top-level wrapper keys such as `restlessMomentsCount`
  /// and `avgSleepStress` are also read from the wrapper when present.
  static GarminSleepDetails? fromGarminJson(Map? json) {
    if (json == null) return null;
    final dto =
        json['dailySleepDTO'] is Map ? json['dailySleepDTO'] as Map : json;
    Object? any(List<String> keys) {
      for (final k in keys) {
        final v = dto[k] ?? json[k];
        if (v != null) return v;
      }
      return null;
    }

    final spo2Summary = dto['spo2SleepSummary'] is Map
        ? dto['spo2SleepSummary'] as Map
        : const {};
    final scores = dto['sleepScores'] is Map ? dto['sleepScores'] as Map : null;
    final d = GarminSleepDetails(
      respRateLowest:
          _resp(any(['lowestRespirationValue', 'lowestRespiration'])),
      respRateHighest:
          _resp(any(['highestRespirationValue', 'highestRespiration'])),
      spo2Lowest: _spo2(spo2Summary['lowestSPO2'] ?? any(['lowestSpO2Value'])),
      avgSleepStress: _stress(any(['avgSleepStress', 'averageSleepStress'])),
      restlessMomentsCount:
          _restless(any(['restlessMomentsCount', 'restlessMoments'])),
      bodyBatteryChange: _bbChange(any(['bodyBatteryChange'])),
      subScores: GarminSleepSubScores.fromGarminJson(scores),
    );
    return d.isEmpty ? null : d;
  }

  GarminSleepDetails mergedWith(GarminSleepDetails? o) => o == null
      ? this
      : GarminSleepDetails(
          respRateLowest: respRateLowest ?? o.respRateLowest,
          respRateHighest: respRateHighest ?? o.respRateHighest,
          spo2Lowest: spo2Lowest ?? o.spo2Lowest,
          avgSleepStress: avgSleepStress ?? o.avgSleepStress,
          restlessMomentsCount: restlessMomentsCount ?? o.restlessMomentsCount,
          bodyBatteryChange: bodyBatteryChange ?? o.bodyBatteryChange,
          subScores: subScores?.mergedWith(o.subScores) ?? o.subScores,
        );

  Map<String, double> toCoachMetrics() => {
        ..._compact({
          'sleep_resp_min': respRateLowest,
          'sleep_resp_max': respRateHighest,
          'sleep_spo2_min': spo2Lowest,
          'sleep_stress_avg': avgSleepStress,
          'restless_moments': restlessMomentsCount?.toDouble(),
          'sleep_body_battery_change': bodyBatteryChange,
        }),
        ...?subScores?.toCoachMetrics(),
      };

  Map<String, dynamic> toJson() => {
        ..._compact({
          'resp_rate_lowest': respRateLowest,
          'resp_rate_highest': respRateHighest,
          'spo2_lowest': spo2Lowest,
          'avg_sleep_stress': avgSleepStress,
          'body_battery_change': bodyBatteryChange,
        }),
        if (restlessMomentsCount != null)
          'restless_moments_count': restlessMomentsCount,
        if (subScores != null && !subScores!.isEmpty)
          'sub_scores': subScores!.toJson(),
      };

  static GarminSleepDetails? fromJson(Map? json) {
    if (json == null) return null;
    final d = GarminSleepDetails(
      respRateLowest: _resp(json['resp_rate_lowest']),
      respRateHighest: _resp(json['resp_rate_highest']),
      spo2Lowest: _spo2(json['spo2_lowest']),
      avgSleepStress: _stress(json['avg_sleep_stress']),
      restlessMomentsCount: _restless(json['restless_moments_count']),
      bodyBatteryChange: _bbChange(json['body_battery_change']),
      subScores: GarminSleepSubScores.fromJson(
        json['sub_scores'] is Map ? json['sub_scores'] as Map : null,
      ),
    );
    return d.isEmpty ? null : d;
  }
}

/// Daily-summary extras (Garmin Connect `usersummary` / GDPR `UDSFile_*`).
class GarminDailyDetails {
  /// Body Battery charged / drained over the day (`bodyBatteryChargedValue`,
  /// `bodyBatteryDrainedValue`; GDPR `bodyBattery.chargedValue/drainedValue`).
  final double? bodyBatteryCharged;
  final double? bodyBatteryDrained;

  /// Body Battery at wake-up (`bodyBatteryAtWakeTime`; GDPR stat list
  /// entry `WAKEUP` / `ATWAKE` when present).
  final double? bodyBatteryAtWake;

  /// Seconds spent per stress bucket (`restStressDuration`, `lowStressDuration`,
  /// `mediumStressDuration`, `highStressDuration`; GDPR
  /// `allDayStress.aggregatorList[TOTAL].restDuration` ...).
  final int? stressRestSec;
  final int? stressLowSec;
  final int? stressMediumSec;
  final int? stressHighSec;

  /// Intensity minutes (`moderateIntensityMinutes`, `vigorousIntensityMinutes`).
  final int? intensityMinutesModerate;
  final int? intensityMinutesVigorous;

  /// Floors climbed (`floorsAscended`, else `floorsAscendedInMeters / 3.048`,
  /// Garmin's 10 ft floor).
  final double? floorsClimbed;

  const GarminDailyDetails({
    this.bodyBatteryCharged,
    this.bodyBatteryDrained,
    this.bodyBatteryAtWake,
    this.stressRestSec,
    this.stressLowSec,
    this.stressMediumSec,
    this.stressHighSec,
    this.intensityMinutesModerate,
    this.intensityMinutesVigorous,
    this.floorsClimbed,
  });

  bool get isEmpty =>
      bodyBatteryCharged == null &&
      bodyBatteryDrained == null &&
      bodyBatteryAtWake == null &&
      stressRestSec == null &&
      stressLowSec == null &&
      stressMediumSec == null &&
      stressHighSec == null &&
      intensityMinutesModerate == null &&
      intensityMinutesVigorous == null &&
      floorsClimbed == null;

  static GarminDailyDetails? fromGarminJson(Map? json) {
    if (json == null) return null;
    final bb =
        json['bodyBattery'] is Map ? json['bodyBattery'] as Map : const {};
    double? bbAtWake;
    final stats = bb['bodyBatteryStatList'];
    if (stats is List) {
      for (final s in stats) {
        if (s is! Map) continue;
        final t = s['bodyBatteryStatType']?.toString().toUpperCase();
        if (t == 'WAKEUP' || t == 'ATWAKE' || t == 'AT_WAKE') {
          bbAtWake ??= _dbl(s['statsValue']);
        }
      }
    }
    Map totalStress = const {};
    final allDay = json['allDayStress'];
    if (allDay is Map && allDay['aggregatorList'] is List) {
      for (final item in allDay['aggregatorList'] as List) {
        if (item is Map && item['type'] == 'TOTAL') {
          totalStress = item;
          break;
        }
      }
    }
    // Garmin writes -1 for "no data": treat any negative as missing so the
    // GDPR aggregator fallback still applies.
    int? secs(Object? a, Object? b) => _secs(a) ?? _secs(b);

    final floorsRaw = _dbl(json['floorsAscended']);
    final floorsM = _dbl(json['floorsAscendedInMeters']);
    final floors =
        _floors(floorsRaw) ?? _floors(floorsM != null ? floorsM / 3.048 : null);
    final d = GarminDailyDetails(
      bodyBatteryCharged:
          _bb(json['bodyBatteryChargedValue']) ?? _bb(bb['chargedValue']),
      bodyBatteryDrained:
          _bb(json['bodyBatteryDrainedValue']) ?? _bb(bb['drainedValue']),
      bodyBatteryAtWake: _bb(json['bodyBatteryAtWakeTime']) ??
          _bb(json['bodyBatteryAtWake']) ??
          _bb(bbAtWake),
      stressRestSec:
          secs(json['restStressDuration'], totalStress['restDuration']),
      stressLowSec: secs(json['lowStressDuration'], totalStress['lowDuration']),
      stressMediumSec:
          secs(json['mediumStressDuration'], totalStress['mediumDuration']),
      stressHighSec:
          secs(json['highStressDuration'], totalStress['highDuration']),
      intensityMinutesModerate: _mins(json['moderateIntensityMinutes']),
      intensityMinutesVigorous: _mins(json['vigorousIntensityMinutes']),
      floorsClimbed: floors,
    );
    return d.isEmpty ? null : d;
  }

  GarminDailyDetails mergedWith(GarminDailyDetails? o) => o == null
      ? this
      : GarminDailyDetails(
          bodyBatteryCharged: bodyBatteryCharged ?? o.bodyBatteryCharged,
          bodyBatteryDrained: bodyBatteryDrained ?? o.bodyBatteryDrained,
          bodyBatteryAtWake: bodyBatteryAtWake ?? o.bodyBatteryAtWake,
          stressRestSec: stressRestSec ?? o.stressRestSec,
          stressLowSec: stressLowSec ?? o.stressLowSec,
          stressMediumSec: stressMediumSec ?? o.stressMediumSec,
          stressHighSec: stressHighSec ?? o.stressHighSec,
          intensityMinutesModerate:
              intensityMinutesModerate ?? o.intensityMinutesModerate,
          intensityMinutesVigorous:
              intensityMinutesVigorous ?? o.intensityMinutesVigorous,
          floorsClimbed: floorsClimbed ?? o.floorsClimbed,
        );

  Map<String, double> toCoachMetrics() => _compact({
        'body_battery_charged': bodyBatteryCharged,
        'body_battery_drained': bodyBatteryDrained,
        'body_battery_at_wake': bodyBatteryAtWake,
        'stress_rest_sec': stressRestSec?.toDouble(),
        'stress_low_sec': stressLowSec?.toDouble(),
        'stress_medium_sec': stressMediumSec?.toDouble(),
        'stress_high_sec': stressHighSec?.toDouble(),
        'intensity_min_moderate': intensityMinutesModerate?.toDouble(),
        'intensity_min_vigorous': intensityMinutesVigorous?.toDouble(),
        'floors_climbed': floorsClimbed,
      });

  Map<String, dynamic> toJson() => {
        ..._compact({
          'body_battery_charged': bodyBatteryCharged,
          'body_battery_drained': bodyBatteryDrained,
          'body_battery_at_wake': bodyBatteryAtWake,
          'floors_climbed': floorsClimbed,
        }),
        if (stressRestSec != null) 'stress_rest_sec': stressRestSec,
        if (stressLowSec != null) 'stress_low_sec': stressLowSec,
        if (stressMediumSec != null) 'stress_medium_sec': stressMediumSec,
        if (stressHighSec != null) 'stress_high_sec': stressHighSec,
        if (intensityMinutesModerate != null)
          'intensity_minutes_moderate': intensityMinutesModerate,
        if (intensityMinutesVigorous != null)
          'intensity_minutes_vigorous': intensityMinutesVigorous,
      };

  static GarminDailyDetails? fromJson(Map? json) {
    if (json == null) return null;
    final d = GarminDailyDetails(
      bodyBatteryCharged: _bb(json['body_battery_charged']),
      bodyBatteryDrained: _bb(json['body_battery_drained']),
      bodyBatteryAtWake: _bb(json['body_battery_at_wake']),
      stressRestSec: _secs(json['stress_rest_sec']),
      stressLowSec: _secs(json['stress_low_sec']),
      stressMediumSec: _secs(json['stress_medium_sec']),
      stressHighSec: _secs(json['stress_high_sec']),
      intensityMinutesModerate: _mins(json['intensity_minutes_moderate']),
      intensityMinutesVigorous: _mins(json['intensity_minutes_vigorous']),
      floorsClimbed: _floors(json['floors_climbed']),
    );
    return d.isEmpty ? null : d;
  }
}

/// Activity extras read from one Garmin activity object. Shared by the
/// Garmin Connect activity parser and the GDPR `summarizedActivities` parser.
///
/// [gdprUnits]: GDPR `summarizedActivities` stores `elevationGain` in cm and
/// `avgSpeed` in cm/ms (×10 = m/s); Garmin Connect uses metres and m/s.
({
  String? activityName,
  double? elevationGainM,
  double? averageSpeedMps,
  double? aerobicTrainingEffect,
  double? anaerobicTrainingEffect,
  double? vo2MaxValue,
}) parseGarminActivityExtras(Map json, {bool gdprUnits = false}) {
  final rawName = (json['activityName'] ?? json['name'])?.toString().trim();
  final elev = _dbl(json['elevationGain']);
  final speed = _dbl(json['averageSpeed']) ?? _dbl(json['avgSpeed']);
  final speedIsGdpr = gdprUnits && json['averageSpeed'] == null;
  return (
    activityName: (rawName == null || rawName.isEmpty) ? null : rawName,
    elevationGainM: _range(
        elev == null ? null : (gdprUnits ? elev / 100.0 : elev), 0.0, 20000.0),
    averageSpeedMps: _range(
        speed == null ? null : (speedIsGdpr ? speed * 10.0 : speed),
        0.0,
        100.0),
    aerobicTrainingEffect:
        _range(_dbl(json['aerobicTrainingEffect']), 0.0, 5.0),
    anaerobicTrainingEffect:
        _range(_dbl(json['anaerobicTrainingEffect']), 0.0, 5.0),
    vo2MaxValue:
        _range(_dbl(json['vO2MaxValue'] ?? json['vo2MaxValue']), 10.0, 100.0),
  );
}

// Plausibility ranges shared by the Garmin parsers and the persistence
// `fromJson` readers, so a stored value is held to the same bounds.
double? _hrvMs(Object? v) => _range(_dbl(v), 1.0, 350.0);
double? _score(Object? v) => _range(_dbl(v), 0.0, 100.0);
double? _resp(Object? v) => _range(_dbl(v), 4.0, 60.0);
double? _spo2(Object? v) => _range(_dbl(v), 50.0, 100.0);
double? _stress(Object? v) => _range(_dbl(v), 0.0, 100.0);
double? _bb(Object? v) => _range(_dbl(v), 0.0, 100.0);
double? _bbChange(Object? v) => _range(_dbl(v), -100.0, 100.0);
double? _floors(Object? v) => _range(_dbl(v), 0.0, 2000.0);
int? _restless(Object? v) => _intIn(v, 0, 2000);
int? _secs(Object? v) => _intIn(v, 0, 86400);
int? _mins(Object? v) => _intIn(v, 0, 1440);

int? _intIn(Object? v, int min, int max) {
  final i = _int(v);
  return (i != null && i >= min && i <= max) ? i : null;
}

Map<String, double> _compact(Map<String, double?> m) => {
      for (final e in m.entries)
        if (e.value != null && e.value!.isFinite) e.key: e.value!,
    };

double? _range(double? v, double min, double max) =>
    (v != null && v.isFinite && v >= min && v <= max) ? v : null;

double? _dbl(Object? v) {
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

int? _int(Object? v) {
  if (v is int) return v;
  if (v is num) return v.isFinite ? v.round() : null;
  if (v is String) {
    final s = v.trim();
    final direct = int.tryParse(s);
    if (direct != null) return direct;
    final d = double.tryParse(s);
    return (d != null && d.isFinite) ? d.round() : null;
  }
  return null;
}
