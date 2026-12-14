// Adapter: the real Körper-Check engine as an [IllnessDetector].
//
// Uses the engine from package:openstrap_analytics directly.
//
// Mapping:
//   NightlyFeatures → KoerperNight (wake-day date, the five signals, sick flag).
//   KoerperCheckDay.light (the damped, user-facing light):
//     learning / noData → baselineReady = false (night not scored),
//     green / yellow / red → the same AlertLevel.
//
// HR-only data (Stanford): the engine needs `minReadySignals` counting
// signals with a baseline before it leaves `learning` (default 2). Pass
// `KoerperCheckConfig(minReadySignals: 1)` to score heart rate alone. Even
// then red is unreachable by design: its hard gate needs two independent
// strong signals (redStrongCount = 2).

import 'package:openstrap_analytics/garmin.dart'
    show
        KoerperCheckConfig,
        KoerperCheckDay,
        KoerperLight,
        KoerperNight,
        koerperCheckSeries;
import 'model.dart';

class EngineDetector implements IllnessDetector {
  final KoerperCheckConfig config;
  const EngineDetector([this.config = const KoerperCheckConfig()]);

  @override
  String get name => 'koerper-check engine';

  @override
  List<NightVerdict> evaluate(List<NightlyFeatures> nights) {
    final input = [for (final n in nights) toEngineNight(n)];
    final byDate = {
      for (final d in koerperCheckSeries(input, config: config)) d.date: d,
    };
    return [
      for (final n in nights) fromEngineDay(n.day, byDate[dayToIso(n.day)]),
    ];
  }
}

KoerperNight toEngineNight(NightlyFeatures n) => KoerperNight(
      date: dayToIso(n.day),
      restingHr: n.restingHr,
      respRate: n.respiratoryRate,
      skinTempDev: n.skinTempDelta,
      hrvMs: n.hrv,
      spo2: n.spo2,
      markedSick: n.sick,
    );

NightVerdict fromEngineDay(int day, KoerperCheckDay? d) {
  final level = switch (d?.light) {
    KoerperLight.red => AlertLevel.red,
    KoerperLight.yellow => AlertLevel.yellow,
    _ => AlertLevel.green,
  };
  final ready = d != null &&
      d.light != KoerperLight.learning &&
      d.light != KoerperLight.noData;
  return NightVerdict(day: day, level: level, baselineReady: ready);
}
