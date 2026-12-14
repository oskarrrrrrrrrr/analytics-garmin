// Small readers over a stored day (DayRecord) and its evaluation JSON
// (GarminDayEvaluation.toJson). Absent stays null: the analytics emit "—" for
// an absent metric and that must never turn into a 0.

import '../store/day_record.dart';

/// `eval[key].value` when it is a number, else null.
double? scalar(Map<String, dynamic>? eval, String key) {
  final m = eval?[key];
  if (m is! Map) return null;
  final v = m['value'];
  return v is num && v.isFinite ? v.toDouble() : null;
}

/// `eval[key].value[field]` when it is a number, else null.
double? field(Map<String, dynamic>? eval, String key, String f) {
  final m = eval?[key];
  if (m is! Map) return null;
  final v = m['value'];
  if (v is! Map) return null;
  final x = v[f];
  return x is num && x.isFinite ? x.toDouble() : null;
}

/// `eval[key].value[field]` as a string.
String? text(Map<String, dynamic>? eval, String key, String f) {
  final m = eval?[key];
  if (m is! Map) return null;
  final v = m['value'];
  return v is Map ? v[f]?.toString() : null;
}

double? confidence(Map<String, dynamic>? eval, String key) {
  final m = eval?[key];
  if (m is! Map) return null;
  if (m['value'] == '—') return null;
  final c = m['confidence'];
  return c is num ? c.toDouble() : null;
}

double? extra(DayRecord? r, String key) {
  final v = r?.extras[key];
  return v is num && v.isFinite ? v.toDouble() : null;
}

String? extraText(DayRecord? r, String key) => r?.extras[key]?.toString();

/// Round to [digits] decimals; null stays null.
num? rnd(num? v, [int digits = 1]) {
  if (v == null || !v.isFinite) return null;
  if (digits == 0) return v.round();
  final s = v.toStringAsFixed(digits);
  return double.parse(s);
}

/// Drop null values (and empty maps/lists) so responses stay compact.
Map<String, Object?> compact(Map<String, Object?> m) {
  final out = <String, Object?>{};
  for (final e in m.entries) {
    final v = e.value;
    if (v == null) continue;
    if (v is Map && v.isEmpty) continue;
    if (v is List && v.isEmpty) continue;
    out[e.key] = v;
  }
  return out;
}

class MetricDef {
  final String key;
  final String unit;
  final String description;
  final double? Function(DayRecord? r, Map<String, dynamic>? e) read;
  const MetricDef(this.key, this.unit, this.description, this.read);
}

double? _sleepHours(DayRecord? r, Map<String, dynamic>? e) {
  final tst = field(e, 'sleep', 'tst_s');
  if (tst != null) return tst / 3600.0;
  final s = r?.input.sleep?.effectiveSleepSec;
  return s == null ? null : s / 3600.0;
}

/// Every metric `get_trend` understands.
final Map<String, MetricDef> trendMetrics = {
  for (final m in <MetricDef>[
    MetricDef('readiness', 'score 0-100',
        'OpenStrap recovery/readiness (HRV, RHR, resp, temp vs your baseline)',
        (r, e) => field(e, 'readiness', 'score')),
    MetricDef('hrv', 'ms', 'Overnight HRV (Garmin nightly average, RMSSD)',
        (r, e) => r?.input.hrvNightlyMs ?? (e?['rmssd'] as num?)?.toDouble()),
    MetricDef('rhr', 'bpm', 'Nocturnal resting heart rate',
        (r, e) => (e?['rhr'] as num?)?.toDouble() ?? r?.input.restingHr),
    MetricDef('resp_rate', 'breaths/min', 'Sleeping respiratory rate',
        (r, e) => r?.input.respRate),
    MetricDef('skin_temp', '°C vs baseline', 'Overnight skin temperature deviation',
        (r, e) => r?.input.skinTempDeltaC),
    MetricDef('spo2', '%', 'Average SpO2', (r, e) => r?.input.spo2Avg),
    MetricDef('sleep_hours', 'h', 'Total sleep time', _sleepHours),
    MetricDef('sleep_performance', '%', 'Sleep vs. sleep need',
        (r, e) => field(e, 'sleep_performance', 'pct')),
    MetricDef('sleep_efficiency', '%', 'Sleep efficiency', (r, e) {
      final x = field(e, 'sleep', 'efficiency');
      return x == null ? null : x * 100.0;
    }),
    MetricDef('deep_min', 'min', 'Deep sleep', (r, e) => field(e, 'sleep', 'deep_min')),
    MetricDef('rem_min', 'min', 'REM sleep', (r, e) => field(e, 'sleep', 'rem_min')),
    MetricDef('sleep_score', '0-100', 'Garmin sleep score',
        (r, e) => r?.input.garminSleepScore),
    MetricDef('strain', '0-21', 'OpenStrap day strain', (r, e) => scalar(e, 'strain_score')),
    MetricDef('trimp', 'TRIMP', 'Banister TRIMP for the day', (r, e) => scalar(e, 'daily_trimp')),
    MetricDef('ctl', 'TRIMP/day', 'Chronic training load (42 d)',
        (r, e) => field(e, 'training_load', 'ctl')),
    MetricDef('atl', 'TRIMP/day', 'Acute training load (7 d)',
        (r, e) => field(e, 'training_load', 'atl')),
    MetricDef('tsb', 'TRIMP/day', 'Form (CTL - ATL)', (r, e) => field(e, 'training_load', 'tsb')),
    MetricDef('body_battery_max', '0-100', 'Body Battery daily high',
        (r, e) => r?.input.bodyBatteryMax),
    MetricDef('body_battery_min', '0-100', 'Body Battery daily low',
        (r, e) => r?.input.bodyBatteryMin),
    MetricDef('body_battery_charge', 'points', 'Body Battery charged during sleep',
        (r, e) => extra(r, 'sleep_body_battery_change')),
    MetricDef('stress', '0-100', 'Garmin average stress', (r, e) => r?.input.stressAvg),
    MetricDef('steps', 'steps', 'Daily steps', (r, e) => r?.input.steps?.toDouble()),
    MetricDef('training_readiness', '0-100', 'Garmin Training Readiness',
        (r, e) => r?.input.garminTrainingReadiness),
  ])
    m.key: m,
};
