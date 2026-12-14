// Synthetic cohort for tests and for running the harness without real data.
//
// Healthy nights: personal mean 50–70 bpm, Gaussian noise (sd 1.5–3 bpm),
// small weekly rhythm and rare single-night outliers (alcohol, late meals).
// Illness: resting HR ramps up from 3 days before onset, peaks +4..+10 bpm at
// day +2, then decays over ~10 days.

import 'dart:math' as math;

import 'model.dart';

List<Participant> syntheticCohort({
  int healthy = 40,
  int sick = 40,
  int nights = 180,
  int seed = 7,
}) {
  final rnd = math.Random(seed);
  double gauss() {
    final u1 = 1 - rnd.nextDouble();
    final u2 = rnd.nextDouble();
    return math.sqrt(-2 * math.log(u1)) * math.cos(2 * math.pi * u2);
  }

  const start = 20000; // arbitrary day number
  final out = <Participant>[];
  for (var p = 0; p < healthy + sick; p++) {
    final isSick = p >= healthy;
    final mean = 50 + rnd.nextDouble() * 20;
    final sd = 1.5 + rnd.nextDouble() * 1.5;
    final peak = 4 + rnd.nextDouble() * 6;
    final onset = start + 60 + rnd.nextInt(nights - 90);
    final list = <NightlyFeatures>[];
    for (var d = start; d < start + nights; d++) {
      if (rnd.nextDouble() < 0.08) continue; // watch not worn
      var hr = mean + sd * gauss() + 0.8 * math.sin(2 * math.pi * d / 7);
      if (rnd.nextDouble() < 0.02) hr += 4 + rnd.nextDouble() * 4;
      if (isSick) {
        final rel = d - onset;
        if (rel >= -3 && rel <= 2) {
          hr += peak * (rel + 4) / 6;
        } else if (rel > 2 && rel <= 12) {
          hr += peak * (12 - rel) / 10;
        }
      }
      list.add(NightlyFeatures(
        day: d,
        restingHr: hr,
        sick: isSick && d >= onset && d <= onset + 14,
      ));
    }
    out.add(Participant(
      id: '${isSick ? 'S' : 'H'}$p',
      nights: list,
      onsets: isSick ? [onset] : const [],
      healthy: !isSick,
    ));
  }
  return out;
}
