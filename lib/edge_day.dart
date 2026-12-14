/// On-demand, local estimates. These do not modify the overnight SI, SRI,
/// or sleep need used by the longitudinal pipeline.
library;

import 'dart:math' as math;
import 'onehz.dart';

/// Five-minute PRV window. Guardrails are conservative engineering choices,
/// not validated cut-offs for diagnosing stress.
StressIndex? restingWindow(
    List<double> timesMs, List<double> rrMs, int startSec) {
  if (timesMs.length != rrMs.length || timesMs.isEmpty) return null;
  final start = startSec * 1000;
  if (timesMs.first < start ||
      timesMs.last >= start + 300000 ||
      timesMs.last - timesMs.first < 270000) return null;
  for (var i = 0; i < timesMs.length; i++) {
    if (!timesMs[i].isFinite ||
        !rrMs[i].isFinite ||
        rrMs[i] <= 0 ||
        (i > 0 &&
            (timesMs[i] - timesMs[i - 1] < 0 ||
                timesMs[i] - timesMs[i - 1] > 10000))) return null;
  }
  final c = correctRr(rrMs, rrTsMs: timesMs);
  if (c.nn.isEmpty || c.cleanFraction < .8 || !c.cleanFraction.isFinite)
    return null;
  final duration = c.nn.fold<double>(0, (a, b) => a + b);
  if (!duration.isFinite || duration < 270000 || duration > 310000) return null;
  for (var i = 1; i < c.nnTimesMs.length; i++) {
    if (c.nnTimesMs[i] - c.nnTimesMs[i - 1] > 10000) return null;
  }
  return baevskyStressIndex(c.nn, nnTimesMs: c.nnTimesMs).value;
}

class EdgeSleep {
  final double? need, efficiency, agreement, calm;
  final int observed, seconds;
  const EdgeSleep._(this.need, this.efficiency, this.agreement, this.calm,
      this.observed, this.seconds);

  /// Phillips SRI = 200 * agreement - 100. Only invert an actual adjacent pair.
  /// Require at least one hour and 80% of the entire main sleep interval.
  factory EdgeSleep(
      {required int seconds,
      required int observed,
      required int high,
      double? asleepMin,
      double? needMin,
      double? efficiency,
      double? pairSri}) {
    final enough = seconds >= 3600 &&
        observed >= 3600 &&
        observed <= seconds &&
        observed >= .8 * seconds &&
        high >= 0 &&
        high <= observed;
    final coverage = asleepMin != null &&
            asleepMin > 0 &&
            asleepMin.isFinite &&
            asleepMin * 60 <= seconds + 30 &&
            needMin != null &&
            needMin.isFinite &&
            needMin > 0
        ? sleepPerformance(asleepMin * 60, needMin * 60).value?.pct
        : null;
    return EdgeSleep._(
        coverage,
        efficiency != null && efficiency >= 0 && efficiency <= 1
            ? efficiency * 100
            : null,
        pairSri != null && pairSri.abs() <= 100 ? (pairSri + 100) / 2 : null,
        enough ? 100 * (observed - high) / observed : null,
        observed,
        seconds);
  }

  /// Experimental, equal-weight geometric mean. Never reweight missing terms.
  double? get performance {
    final parts = [need, efficiency, agreement, calm];
    if (parts.contains(null)) return null;
    return math.pow(parts.fold<double>(1, (a, b) => a * b!), .25).toDouble();
  }
}

/// Conservative movement veto for a gravity-only band. Require a near-1g
/// vector and exclude abrupt changes between consecutive observations.
/// A missing vector never proves stillness.
typedef GravityVector = (double, double, double);
bool stillGravity(GravityVector current, GravityVector? previous) {
  double squared(double v) => v * v;
  final (x, y, z) = current;
  final magnitude = squared(x) + squared(y) + squared(z);
  if (!magnitude.isFinite || magnitude < .81 || magnitude > 1.21) return false;
  if (previous == null) return true;
  return squared(x - previous.$1) +
          squared(y - previous.$2) +
          squared(z - previous.$3) <=
      .01;
}

/// Low-confidence motion screening for a single closed 5-minute window.
/// A raw, unverified cadence byte is deliberately not a measurement here.
/// Motion on a second without a beat must still veto the window.
class RestingBin {
  RestingBin(this.start);
  final int start;
  final _observed = <int>{};
  final _times = <double>[], _intervals = <double>[];
  bool _blocked = false;
  GravityVector? _last;
  int? _lastSec;

  void observe(int second,
      {required double? heartRate,
      required bool invalid,
      double? dynamicG,
      GravityVector? gravity}) {
    if (second < start || second >= start + 300) return;
    if (invalid || heartRate == 0 || (heartRate != null && heartRate > 100)) {
      _blocked = true;
      return;
    }
    if (dynamicG != null) {
      if (!dynamicG.isFinite || dynamicG < 0 || dynamicG > .1) {
        _blocked = true;
        return;
      }
    } else if (gravity != null) {
      if (!stillGravity(gravity, _lastSec == second - 1 ? _last : null)) {
        _blocked = true;
        return;
      }
      _last = gravity;
      _lastSec = second;
    } else {
      return;
    }
    if (heartRate != null && heartRate >= 30 && heartRate <= 100) {
      _observed.add(second);
    }
  }

  void beat(int second, double milliseconds, double interval) {
    if (!_observed.contains(second) ||
        milliseconds < start * 1000 ||
        milliseconds >= (start + 300) * 1000) return;
    _times.add(milliseconds);
    _intervals.add(interval);
  }

  StressIndex? get estimate {
    if (_blocked || _observed.length < 270) return null;
    return restingWindow(_times, _intervals, start);
  }
}
