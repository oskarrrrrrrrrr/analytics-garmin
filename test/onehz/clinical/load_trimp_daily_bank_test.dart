// Daily-load banking (adopted from Tom's edge-estimates, 3d0ef20/265d74d/7d59889):
// quiet minutes before a walk must not cancel the day's effort.
import 'package:openstrap_analytics/onehz.dart';
import 'package:test/test.dart';

void main() {
  test('rest before a walk cannot cancel it or accumulate as a credit', () {
    double load(List<double> minutes, {bool daily = true}) =>
        netTrimpAboveQuiet(minutes,
                restingHr: 50,
                maxHr: 190,
                quietHrr: .2,
                sex: Sex.male,
                bankDailyLoad: daily)!
            .net;
    final rest = List.filled(180, 60.0);
    final walk = List.filled(8, 99.0);
    expect(load(rest), 0);
    expect(load(walk), greaterThan(0));
    expect(load([...rest, ...walk, ...rest]), load(walk));
    expect(load([...walk, ...rest, ...walk]), closeTo(2 * load(walk), 1e-10));
    expect(load([...walk, ...rest, 79, 76]), load(walk));
    expect(load([...rest, ...walk], daily: false), 0);
    // Repeated brief increases separated by below-baseline readings are
    // not independent workouts. The sustained excursion is what counts.
    final noise = [for (var i = 0; i < 300; i++) ...[79.0, 76.0]];
    expect(load(noise), closeTo(load([79]), 1e-10));
    expect(load(noise), lessThan(load(walk)));
  });
  test(
      'daily load retains ordinary effort without adding every pulse fluctuation',
      () {
    final minutes = [
      ...List.filled(20, 99.0),
      ...List.filled(90, 60.0),
      ...List.filled(20, 150.0)
    ];
    final curve = strainCurveFromSeries(minutes,
        restingHr: 50,
        maxHr: 190,
        quietHrr: .2,
        sex: Sex.male,
        bankDailyLoad: true)!;
    expect(curve[19], greaterThan(0));
    expect(curve[109], curve[19]);
    expect(curve.last, greaterThan(curve[109]));
    final net = netTrimpAboveQuiet(minutes,
        restingHr: 50,
        maxHr: 190,
        quietHrr: .2,
        sex: Sex.male,
        bankDailyLoad: true)!;
    expect(curve.last, strainFromNetTrimp(net.net));
    expect(
        curve.last,
        strainScoreFromSeries(minutes,
                restingHr: 50,
                maxHr: 190,
                quietHrr: .2,
                sex: Sex.male,
                quietSettled: true,
                bankDailyLoad: true)
            .value);
    expect(
        netTrimpAboveQuiet(minutes,
            restingHr: 50,
            maxHr: 190,
            quietHrr: null,
            sex: Sex.male,
            bankDailyLoad: true),
        isNull);
  });

  test('minuteKeys catches a sustained daily pulse rise above a sitting baseline',
      () {
    // 10 quiet sitting minutes at 60 bpm (HRR ~0.071), followed by 6 minutes
    // at 85 bpm (HRR 0.25, still below a high quietHrr of 0.30).
    final minutes = [...List.filled(10, 60.0), ...List.filled(6, 85.0)];
    final keys = List.generate(minutes.length, (i) => 1000 + i);
    final withoutKeys = netTrimpAboveQuiet(minutes,
        restingHr: 50,
        maxHr: 190,
        quietHrr: .30,
        sex: Sex.male,
        bankDailyLoad: true)!;
    final withKeys = netTrimpAboveQuiet(minutes,
        restingHr: 50,
        maxHr: 190,
        quietHrr: .30,
        sex: Sex.male,
        bankDailyLoad: true,
        minuteKeys: keys)!;
    expect(withoutKeys.net, 0);
    expect(withKeys.net, greaterThan(0));
    // Mismatched minuteKeys length returns null.
    expect(
        netTrimpAboveQuiet(minutes,
            restingHr: 50,
            maxHr: 190,
            quietHrr: .30,
            sex: Sex.male,
            bankDailyLoad: true,
            minuteKeys: [1, 2]),
        isNull);
  });
}
