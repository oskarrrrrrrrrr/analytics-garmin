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
const List<String> kGarminHrvStatuses = ['balanced', 'unbalanced', 'low', 'poor'];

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
    double? ms(Object? v) => _range(_dbl(v), 1.0, 350.0);
    final d = GarminHrvDetails(
      status: normalizeStatus(m['status'] ?? m['hrvStatus']),
      weeklyAvgMs: ms(m['weeklyAvg'] ?? m['weeklyAverage']),
      lastNight5MinHighMs: ms(m['lastNight5MinHigh']),
      baselineLowUpperMs: ms(base['lowUpper'] ?? m['baselineLowUpper']),
      baselineBalancedLowMs:
          ms(base['balancedLow'] ?? m['baselineBalancedLow']),
      baselineBalancedUpperMs:
          ms(base['balancedUpper'] ?? m['baselineBalancedUpper']),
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
      weeklyAvgMs: _dbl(json['weekly_avg_ms']),
      lastNight5MinHighMs: _dbl(json['last_night_5min_high_ms']),
      baselineLowUpperMs: _dbl(json['baseline_low_upper_ms']),
      baselineBalancedLowMs: _dbl(json['baseline_balanced_low_ms']),
      baselineBalancedUpperMs: _dbl(json['baseline_balanced_upper_ms']),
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
    'awakenings_count': ['awakeningsCountScore', 'awakeCount'],
    'awake_time': ['awakeTimeScore', 'awakeTime'],
    'restfulness': ['restfulnessScore', 'restfulness', 'restlessness'],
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
        final v = raw is Map ? null : _dbl(raw);
        final r = _range(v, 0.0, 100.0);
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
      duration: _dbl(json['duration']),
      quality: _dbl(json['quality']),
      recovery: _dbl(json['recovery']),
      rem: _dbl(json['rem']),
      deep: _dbl(json['deep']),
      light: _dbl(json['light']),
      awakeningsCount: _dbl(json['awakenings_count']),
      awakeTime: _dbl(json['awake_time']),
      restfulness: _dbl(json['restfulness']),
      interruptions: _dbl(json['interruptions']),
      stress: _dbl(json['stress']),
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
class GarminSleepDetails {
  /// Respiration during sleep, breaths/min (`averageRespirationValue`,
  /// `lowestRespirationValue`, `highestRespirationValue`).
  final double? respRateAvg;
  final double? respRateLowest;
  final double? respRateHighest;

  /// Sleep SpO2 in % (`averageSpO2Value` / `lowestSpO2Value`, or GDPR
  /// `spo2SleepSummary.averageSPO2` / `lowestSPO2`).
  final double? spo2Avg;
  final double? spo2Lowest;

  /// Skin temperature deviation from the personal baseline, °C
  /// (`avgSkinTempDeviationC`). Relative signal, not core temperature.
  final double? skinTempDeviationC;

  /// Average stress during sleep, 0..100 (`avgSleepStress`).
  final double? avgSleepStress;

  /// Number of restless moments (`restlessMomentsCount`).
  final int? restlessMomentsCount;

  /// Garmin sleep sub-scores, null when the payload carries none.
  final GarminSleepSubScores? subScores;

  const GarminSleepDetails({
    this.respRateAvg,
    this.respRateLowest,
    this.respRateHighest,
    this.spo2Avg,
    this.spo2Lowest,
    this.skinTempDeviationC,
    this.avgSleepStress,
    this.restlessMomentsCount,
    this.subScores,
  });

  bool get isEmpty =>
      respRateAvg == null &&
      respRateLowest == null &&
      respRateHighest == null &&
      spo2Avg == null &&
      spo2Lowest == null &&
      skinTempDeviationC == null &&
      avgSleepStress == null &&
      restlessMomentsCount == null &&
      (subScores?.isEmpty ?? true);

  /// Parse a Garmin sleep DTO (or a payload wrapping it under
  /// `dailySleepDTO`). Top-level wrapper keys such as `restlessMomentsCount`
  /// and `avgSleepStress` are also read from the wrapper when present.
  static GarminSleepDetails? fromGarminJson(Map? json) {
    if (json == null) return null;
    final dto = json['dailySleepDTO'] is Map ? json['dailySleepDTO'] as Map : json;
    Object? any(List<String> keys) {
      for (final k in keys) {
        final v = dto[k] ?? json[k];
        if (v != null) return v;
      }
      return null;
    }

    final spo2Summary =
        dto['spo2SleepSummary'] is Map ? dto['spo2SleepSummary'] as Map : const {};
    double? resp(Object? v) => _range(_dbl(v), 4.0, 60.0);
    double? spo2(Object? v) => _range(_dbl(v), 50.0, 100.0);
    final restless = _int(any(['restlessMomentsCount', 'restlessMoments']));
    final scores = dto['sleepScores'] is Map ? dto['sleepScores'] as Map : null;
    final d = GarminSleepDetails(
      respRateAvg: resp(any(['averageRespirationValue', 'averageRespiration'])),
      respRateLowest: resp(any(['lowestRespirationValue', 'lowestRespiration'])),
      respRateHighest:
          resp(any(['highestRespirationValue', 'highestRespiration'])),
      spo2Avg: spo2(spo2Summary['averageSPO2'] ?? any(['averageSpO2Value'])),
      spo2Lowest: spo2(spo2Summary['lowestSPO2'] ?? any(['lowestSpO2Value'])),
      skinTempDeviationC:
          _range(_dbl(any(['avgSkinTempDeviationC'])), -5.0, 5.0),
      avgSleepStress:
          _range(_dbl(any(['avgSleepStress', 'averageSleepStress'])), 0.0, 100.0),
      restlessMomentsCount:
          (restless != null && restless >= 0 && restless <= 2000) ? restless : null,
      subScores: GarminSleepSubScores.fromGarminJson(scores),
    );
    return d.isEmpty ? null : d;
  }

  GarminSleepDetails mergedWith(GarminSleepDetails? o) => o == null
      ? this
      : GarminSleepDetails(
          respRateAvg: respRateAvg ?? o.respRateAvg,
          respRateLowest: respRateLowest ?? o.respRateLowest,
          respRateHighest: respRateHighest ?? o.respRateHighest,
          spo2Avg: spo2Avg ?? o.spo2Avg,
          spo2Lowest: spo2Lowest ?? o.spo2Lowest,
          skinTempDeviationC: skinTempDeviationC ?? o.skinTempDeviationC,
          avgSleepStress: avgSleepStress ?? o.avgSleepStress,
          restlessMomentsCount: restlessMomentsCount ?? o.restlessMomentsCount,
          subScores: subScores?.mergedWith(o.subScores) ?? o.subScores,
        );

  Map<String, double> toCoachMetrics() => {
        ..._compact({
          'sleep_resp_avg': respRateAvg,
          'sleep_resp_min': respRateLowest,
          'sleep_resp_max': respRateHighest,
          'sleep_spo2_avg': spo2Avg,
          'sleep_spo2_min': spo2Lowest,
          'skin_temp_dev_c': skinTempDeviationC,
          'sleep_stress_avg': avgSleepStress,
          'restless_moments': restlessMomentsCount?.toDouble(),
        }),
        ...?subScores?.toCoachMetrics(),
      };

  Map<String, dynamic> toJson() => {
        ..._compact({
          'resp_rate_avg': respRateAvg,
          'resp_rate_lowest': respRateLowest,
          'resp_rate_highest': respRateHighest,
          'spo2_avg': spo2Avg,
          'spo2_lowest': spo2Lowest,
          'skin_temp_deviation_c': skinTempDeviationC,
          'avg_sleep_stress': avgSleepStress,
        }),
        if (restlessMomentsCount != null)
          'restless_moments_count': restlessMomentsCount,
        if (subScores != null && !subScores!.isEmpty)
          'sub_scores': subScores!.toJson(),
      };

  static GarminSleepDetails? fromJson(Map? json) {
    if (json == null) return null;
    final d = GarminSleepDetails(
      respRateAvg: _dbl(json['resp_rate_avg']),
      respRateLowest: _dbl(json['resp_rate_lowest']),
      respRateHighest: _dbl(json['resp_rate_highest']),
      spo2Avg: _dbl(json['spo2_avg']),
      spo2Lowest: _dbl(json['spo2_lowest']),
      skinTempDeviationC: _dbl(json['skin_temp_deviation_c']),
      avgSleepStress: _dbl(json['avg_sleep_stress']),
      restlessMomentsCount: _int(json['restless_moments_count']),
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
    final bb = json['bodyBattery'] is Map ? json['bodyBattery'] as Map : const {};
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
    double? bbv(Object? v) => _range(_dbl(v), 0.0, 100.0);
    int? secs(Object? a, Object? b) {
      final v = _int(a) ?? _int(b);
      return (v != null && v >= 0 && v <= 86400) ? v : null;
    }

    int? mins(Object? v) {
      final m = _int(v);
      return (m != null && m >= 0 && m <= 1440) ? m : null;
    }

    final floorsRaw = _dbl(json['floorsAscended']);
    final floorsM = _dbl(json['floorsAscendedInMeters']);
    final floors = _range(floorsRaw ?? (floorsM != null ? floorsM / 3.048 : null),
        0.0, 2000.0);
    final d = GarminDailyDetails(
      bodyBatteryCharged:
          bbv(json['bodyBatteryChargedValue'] ?? bb['chargedValue']),
      bodyBatteryDrained:
          bbv(json['bodyBatteryDrainedValue'] ?? bb['drainedValue']),
      bodyBatteryAtWake: bbv(json['bodyBatteryAtWakeTime'] ??
          json['bodyBatteryAtWake'] ??
          bbAtWake),
      stressRestSec:
          secs(json['restStressDuration'], totalStress['restDuration']),
      stressLowSec: secs(json['lowStressDuration'], totalStress['lowDuration']),
      stressMediumSec:
          secs(json['mediumStressDuration'], totalStress['mediumDuration']),
      stressHighSec:
          secs(json['highStressDuration'], totalStress['highDuration']),
      intensityMinutesModerate: mins(json['moderateIntensityMinutes']),
      intensityMinutesVigorous: mins(json['vigorousIntensityMinutes']),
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
      bodyBatteryCharged: _dbl(json['body_battery_charged']),
      bodyBatteryDrained: _dbl(json['body_battery_drained']),
      bodyBatteryAtWake: _dbl(json['body_battery_at_wake']),
      stressRestSec: _int(json['stress_rest_sec']),
      stressLowSec: _int(json['stress_low_sec']),
      stressMediumSec: _int(json['stress_medium_sec']),
      stressHighSec: _int(json['stress_high_sec']),
      intensityMinutesModerate: _int(json['intensity_minutes_moderate']),
      intensityMinutesVigorous: _int(json['intensity_minutes_vigorous']),
      floorsClimbed: _dbl(json['floors_climbed']),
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
    elevationGainM:
        _range(elev == null ? null : (gdprUnits ? elev / 100.0 : elev), 0.0, 20000.0),
    averageSpeedMps: _range(
        speed == null ? null : (speedIsGdpr ? speed * 10.0 : speed), 0.0, 100.0),
    aerobicTrainingEffect: _range(_dbl(json['aerobicTrainingEffect']), 0.0, 5.0),
    anaerobicTrainingEffect:
        _range(_dbl(json['anaerobicTrainingEffect']), 0.0, 5.0),
    vo2MaxValue: _range(_dbl(json['vO2MaxValue'] ?? json['vo2MaxValue']), 10.0, 100.0),
  );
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
