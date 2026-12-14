// Reference detector: resting heart rate only, following the Körper-Check
// rules agreed for the engine:
//
//   * baseline = the last 28 calendar nights before the night being scored,
//     skipping the 2 most recent nights and any night flagged sick;
//   * at least 14 valid baseline nights, otherwise "baseline not ready";
//   * robust z = (x − median) / (1.4826 · MAD), with a floor on the scale;
//   * one-sided CUSUM S_t = max(0, S_{t−1} + z_t − k) on top;
//   * yellow if z ≥ zYellow or S ≥ h/2, red if z ≥ zRed or S ≥ h.
//
// This exists so the harness can measure something before the real engine is
// merged. It is deliberately small and dependency-free.

import 'model.dart';

class ReferenceParams {
  /// Robust-z threshold for yellow. Red is [zYellow] + [zRedOffset].
  final double zYellow;
  final double zRedOffset;

  /// CUSUM allowance k (in z units) and decision interval h.
  final double cusumK;
  final double cusumH;

  final int baselineNights;
  final int excludeRecent;
  final int minBaseline;

  /// Floor on the robust scale (1.4826·MAD), in bpm. Stops a very quiet
  /// baseline from turning a 1 bpm wobble into a large z.
  final double minScale;

  /// A gap of more than this many missing nights resets the CUSUM.
  final int cusumResetGap;

  const ReferenceParams({
    this.zYellow = 2.0,
    this.zRedOffset = 1.0,
    this.cusumK = 0.5,
    this.cusumH = 5.0,
    this.baselineNights = 28,
    this.excludeRecent = 2,
    this.minBaseline = 14,
    this.minScale = 1.0,
    this.cusumResetGap = 3,
  });

  double get zRed => zYellow + zRedOffset;

  String get label =>
      'z≥${zYellow.toStringAsFixed(1)} k=${cusumK.toStringAsFixed(2)} '
      'h=${cusumH.toStringAsFixed(0)}';
}

/// Thresholds picked by the documented selection rule (max hit rate with
/// pooled false alarms ≤ 1 per person-month, alert at red) on the Stanford
/// grid. In-sample choice; the same rule was stable in 116 of 117
/// leave-one-participant-out folds (docs/KOERPER-CHECK-VALIDATION.md).
const recommendedParams = ReferenceParams(zYellow: 2.5, cusumK: 0.25, cusumH: 3);

double median(List<double> xs) {
  final s = [...xs]..sort();
  final n = s.length;
  if (n == 0) return double.nan;
  return n.isOdd ? s[n ~/ 2] : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
}

/// Median absolute deviation (unscaled).
double mad(List<double> xs, double med) =>
    median([for (final x in xs) (x - med).abs()]);

class ReferenceHrDetector implements IllnessDetector {
  final ReferenceParams p;
  const ReferenceHrDetector([this.p = const ReferenceParams()]);

  @override
  String get name => 'reference-rhr (${p.label})';

  @override
  List<NightVerdict> evaluate(List<NightlyFeatures> nights) {
    final out = <NightVerdict>[];
    var s = 0.0;
    int? lastScoredDay;
    for (var i = 0; i < nights.length; i++) {
      final night = nights[i];
      final x = night.restingHr;
      // Baseline: calendar window [day − excludeRecent − baselineNights,
      // day − excludeRecent − 1]. Nights are sorted, so walk backwards.
      final hi = night.day - p.excludeRecent - 1;
      final lo = hi - p.baselineNights + 1;
      final base = <double>[];
      for (var j = i - 1; j >= 0; j--) {
        final d = nights[j].day;
        if (d < lo) break;
        if (d > hi) continue;
        final v = nights[j].restingHr;
        if (v != null && !nights[j].sick) base.add(v);
      }
      if (x == null || base.length < p.minBaseline) {
        out.add(NightVerdict(
            day: night.day, level: AlertLevel.green, baselineReady: false));
        continue;
      }
      if (lastScoredDay != null &&
          night.day - lastScoredDay - 1 > p.cusumResetGap) {
        s = 0;
      }
      lastScoredDay = night.day;
      final med = median(base);
      var scale = 1.4826 * mad(base, med);
      if (scale < p.minScale) scale = p.minScale;
      final z = (x - med) / scale;
      s = s + z - p.cusumK;
      if (s < 0) s = 0;
      final AlertLevel level;
      if (z >= p.zRed || s >= p.cusumH) {
        level = AlertLevel.red;
      } else if (z >= p.zYellow || s >= p.cusumH / 2) {
        level = AlertLevel.yellow;
      } else {
        level = AlertLevel.green;
      }
      out.add(NightVerdict(
          day: night.day, level: level, baselineReady: true, score: z));
    }
    return out;
  }
}
