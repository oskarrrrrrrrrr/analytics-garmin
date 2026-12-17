import 'package:test/test.dart';
import 'package:openstrap_analytics/onehz.dart';

void main() {
  test('missing edges cannot extend an exactly qualifying dip', () {
    final hr = <double>[0, double.nan, ...List.filled(120, 50.0), 0, 0];
    final w = hrLedSleepWindow(hr, List.generate(hr.length, (i) => 1000 + i),
        hrBaseline: [80], minDurationSec: 120, smoothSec: 30);
    expect(w?.onsetSec, 1002);
    expect(w?.offsetSec, 1122);
    expect(w?.durationSec, 120);
  });

  test('sparse awake samples never move onset across a recording gap', () {
    final hr = <double>[...List.filled(40, 90.0), ...List.filled(20, 50.0)];
    final ts = [
      ...List.generate(40, (i) => i),
      ...List.generate(20, (i) => 500 + i * 2)
    ];
    final w = hrLedSleepWindow(hr, ts,
        hrBaseline: [80], minDurationSec: 30, smoothSec: 60);
    expect(w?.onsetSec, 500);
    expect(w?.offsetSec, 539);
  });

  test('a brief internal dropout is bridged but a long one splits runs', () {
    for (final gap in [5, 40]) {
      final hr = <double>[
        ...List.filled(80, 50.0),
        ...List.filled(gap, 0.0),
        ...List.filled(50, 50.0)
      ];
      final w = hrLedSleepWindow(hr, List.generate(hr.length, (i) => i),
          hrBaseline: [80],
          minDurationSec: 60,
          bridgeGapSec: 30,
          smoothSec: 100);
      expect(w?.offsetSec, gap == 5 ? 135 : 80);
    }
  });

  group('hrLedSleepWindow (Approach 2 fallback)', () {
    // Build a day: active morning (~72 bpm), a sustained night dip (~50 bpm),
    // active tail. tsSec is contiguous 1 Hz from an arbitrary epoch.
    ({List<double> hr, List<int> ts}) day(int dayH, int nightH, int tailH,
        {double nightBpm = 50, List<int> arouseAt = const []}) {
      final hr = <double>[];
      final ts = <int>[];
      const t0 = 1700000000;
      var t = t0;
      void seg(int secs, double bpm, {bool noise = false}) {
        for (var i = 0; i < secs; i++) {
          hr.add(bpm + (noise ? 6 * ((i % 7) - 3) : 0.0));
          ts.add(t++);
        }
      }

      seg(dayH * 3600, 72, noise: true);
      final nightStart = hr.length;
      seg(nightH * 3600, nightBpm);
      for (final a in arouseAt) {
        final idx = nightStart + a;
        if (idx < hr.length) hr[idx] = 80; // brief arousal spike
      }
      seg(tailH * 3600, 72, noise: true);
      return (hr: hr, ts: ts);
    }

    test('sustained night dip → finds a window of ~the dip length', () {
      final d = day(2, 7, 1);
      final w = hrLedSleepWindow(d.hr, d.ts,
          hrBaseline: List<double>.filled(120, 72));
      expect(w, isNotNull);
      // ~7h dip (bridge tolerates the edges); well over the 2h floor.
      expect(w!.durationSec, greaterThan(6 * 3600));
      expect(w.durationSec, lessThan(8 * 3600));
      expect(w.thresholdBpm, lessThan(72));
    });

    test('brief arousals do not fragment the dip', () {
      final d = day(2, 7, 1, arouseAt: [2 * 3600, 4 * 3600, 5 * 3600 + 1800]);
      final w = hrLedSleepWindow(d.hr, d.ts,
          hrBaseline: List<double>.filled(120, 72));
      expect(w, isNotNull);
      expect(w!.durationSec, greaterThan(6 * 3600));
    });

    test('no dip (flat elevated HR all day) → null', () {
      final hr = <double>[];
      final ts = <int>[];
      const t0 = 1700000000;
      for (var i = 0; i < 6 * 3600; i++) {
        hr.add(74 + (i % 5).toDouble());
        ts.add(t0 + i);
      }
      final w =
          hrLedSleepWindow(hr, ts, hrBaseline: List<double>.filled(60, 75));
      expect(w, isNull);
    });

    test('dip too short (<2h) → null', () {
      final d = day(2, 1, 1); // only a 1h dip
      final w = hrLedSleepWindow(d.hr, d.ts,
          hrBaseline: List<double>.filled(120, 72));
      expect(w, isNull);
    });

    test('an awake stretch ending at a recording hole is not bridged into', () {
      // 3 h @50, 20 min @80, 6 min hole, 1 h @50. Pre-fix the look-ahead
      // stopped on the hole, accepted the low sample after it, and the run
      // ended on the last awake sample: offset t0+12000 instead of ~t0+10800.
      final hr = <double>[];
      final ts = <int>[];
      const t0 = 1700000000;
      var t = t0;
      void seg(int secs, double bpm) {
        for (var i = 0; i < secs; i++) {
          hr.add(bpm);
          ts.add(t++);
        }
      }

      seg(3 * 3600, 50);
      seg(20 * 60, 80);
      t += 6 * 60;
      seg(3600, 50);
      final w =
          hrLedSleepWindow(hr, ts, hrBaseline: List<double>.filled(120, 75));
      expect(w, isNotNull);
      expect(w!.offsetSec, lessThanOrEqualTo(t0 + 3 * 3600 + 300),
          reason: 'pre-fix: t0+12000, the end of the awake stretch');
    });

    test('a run starting right after a recording hole keeps its first sample',
        () {
      final hr = <double>[];
      final ts = <int>[];
      const t0 = 1700000000;
      var t = t0;
      void seg(int secs, double bpm) {
        for (var i = 0; i < secs; i++) {
          hr.add(bpm);
          ts.add(t++);
        }
      }

      seg(3 * 3600, 50);
      t += 6 * 60;
      final afterHole = t;
      seg(4 * 3600, 50);
      final w =
          hrLedSleepWindow(hr, ts, hrBaseline: List<double>.filled(120, 75));
      expect(w, isNotNull);
      expect(w!.onsetSec, afterHole);
    });
  });
}
