import 'package:openstrap_analytics/edge.dart';
import 'package:test/test.dart';

void main() {
  test('gravity-only bands reject jumps, missing and corrupt gravity', () {
    expect(stillGravity((0, 0, 1), (0, 0, 1)), isTrue);
    expect(stillGravity((0, 0, 1), (0, 1, 0)), isFalse);
    expect(stillGravity((0, 0, 0), null), isFalse);
    expect(stillGravity((0, 0, double.nan), null), isFalse);
  });
  test('invalid, flat, short and interrupted windows abstain', () {
    final ts = List.generate(300, (i) => 1000.0 * i);
    final rr = List.generate(300, (i) => 980.0 + 2 * (i % 21));
    expect(restingWindow(ts, rr, 0)?.si, greaterThan(0));
    expect(restingWindow(ts, List.filled(300, 1000), 0), isNull);
    expect(restingWindow(ts.sublist(30), rr.sublist(30), 0), isNull);
    expect(
      restingWindow(
        [...ts]..removeRange(20, 33),
        [...rr]..removeRange(20, 33),
        0,
      ),
      isNull,
    );
    expect(restingWindow(ts, [...rr]..[0] = double.nan, 0), isNull);
  });
  test(
    'sleep requires four inputs, actual coverage, valid pair and full hour',
    () {
      EdgeSleep estimate({double? pair = 60, int observed = 4800}) => EdgeSleep(
            seconds: 6000,
            observed: observed,
            high: 960,
            asleepMin: 80,
            needMin: 100,
            efficiency: .8,
            pairSri: pair,
          );
      expect(estimate().performance, closeTo(80, 1e-8));
      expect(estimate(pair: null).performance, isNull);
      expect(estimate(pair: 101).agreement, isNull);
      expect(estimate(observed: 4799).calm, isNull);
      expect(EdgeSleep(seconds: 3300, observed: 3300, high: 0).calm, isNull);
    },
  );

  test('observed seconds are unique and motion vetoes even without a beat', () {
    RestingBin sample(int seconds, {double? motion = .01}) {
      final bin = RestingBin(0);
      for (var t = 0; t < seconds; t++) {
        for (var i = 0; i < 2; i++) {
          bin.observe(t, heartRate: 60, invalid: false, dynamicG: motion);
        }
        bin.beat(t, t * 1000.0, 980.0 + 2 * (t % 21));
      }
      return bin;
    }

    final clean = sample(300);
    expect(clean.estimate, isNotNull);
    expect(sample(300, motion: null).estimate, isNull);
    expect(sample(300, motion: double.nan).estimate, isNull);
    expect(sample(260).estimate, isNull);
    clean.observe(11, heartRate: null, invalid: false, dynamicG: .23);
    expect(clean.estimate, isNull);
  });
}
