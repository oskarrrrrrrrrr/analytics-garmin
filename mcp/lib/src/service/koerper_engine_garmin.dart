// Körper-Check engine adapter: maps cached DayRecords onto the engine in
// openstrap_analytics (lib/src/garmin/koerper_check.dart) and trims its
// verdict to what a chat answer needs.

import 'package:openstrap_analytics/garmin.dart';

import '../store/day_record.dart';
import 'koerper_hook.dart';
import 'metrics.dart' show compact, rnd;

class GarminKoerperCheckEngine implements KoerperCheckEngine {
  final KoerperCheckConfig config;
  const GarminKoerperCheckEngine([this.config = const KoerperCheckConfig()]);

  @override
  String get name => 'openstrap_analytics koerper_check';

  @override
  Map<String, Object?>? check(List<DayRecord> history, {String? date}) {
    final nights = [
      for (final r in history)
        KoerperNight.fromGarminDay(
          r.input,
          // Garmin's overnight Body Battery charge and sleep stress come from
          // the sleep payload (DayRecord.extras), not the day summary.
          bodyBatteryCharge: _num(r.extras['sleep_body_battery_change']),
          sleepStress: _num(r.extras['sleep_stress_avg']),
        ),
    ];
    final day = koerperCheck(nights, date: date, config: config);
    if (day == null) return null;
    return compact({
      'date': day.date,
      'light': day.light.name,
      if (day.rawLight != day.light) 'raw_light': day.rawLight.name,
      'confidence': day.confidence.name,
      'score': rnd(day.score, 2),
      'signals': '${day.signalsAvailable}/${day.signalsTotal}',
      'reasons': [
        for (final r in day.reasons)
          compact({
            'signal': r.signal.name,
            'kind': r.kind.name,
            'delta': rnd(r.delta, 2),
            'delta_pct': rnd(r.deltaPct, 1),
            'nights': r.nights,
          }),
      ],
      'outside': [
        for (final s in day.signals)
          if (s.outside)
            compact({
              'signal': s.signal.name,
              'value': rnd(s.value, 2),
              'median': rnd(s.baselineMedian, 2),
              'range': s.rangeLow == null
                  ? null
                  : [rnd(s.rangeLow, 2), rnd(s.rangeHigh, 2)],
              'z': rnd(s.z, 1),
            }),
      ],
      'learning': [
        for (final s in day.signals)
          if (s.state == KoerperSignalState.learning) s.signal.name,
      ],
      'confounders': [for (final c in day.confounders) c.name],
      'likely_cause': day.likelyCause?.name,
      'damped': day.damped ? true : null,
      'note': 'A state, not a diagnosis. Only red should prompt action.',
    });
  }

  static double? _num(Object? v) => v is num && v.isFinite ? v.toDouble() : null;
}
