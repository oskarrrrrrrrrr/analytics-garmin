import 'dart:math' as math;

import 'package:openstrap_analytics/garmin.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Fixtures
//
// Healthy nights follow a shuffled period-7 pattern of ±1.5, ±1, ±0.5, 0 (×amp)
// around a base value. Any 28 consecutive nights hold exactly 4 of each phase,
// so the baseline median is the base and the MAD is amp — the scale is known
// exactly and tests can place a night at a chosen z. The order is shuffled so
// healthy nights never rise three nights in a row.
// ---------------------------------------------------------------------------

const _base = {
  KoerperSignal.respRate: 14.0,
  KoerperSignal.restingHr: 55.0,
  KoerperSignal.skinTemp: 0.0,
  KoerperSignal.hrv: 50.0,
  KoerperSignal.spo2: 96.0,
  KoerperSignal.bodyBatteryCharge: 60.0,
  KoerperSignal.sleepStress: 20.0,
};

const _amp = {
  KoerperSignal.respRate: 0.3,
  KoerperSignal.restingHr: 1.0,
  KoerperSignal.skinTemp: 0.1,
  KoerperSignal.hrv: 3.0,
  KoerperSignal.spo2: 0.5,
  KoerperSignal.bodyBatteryCharge: 3.0,
  KoerperSignal.sleepStress: 2.0,
};

const _pattern = [0.0, 1.5, -1.0, 0.5, -1.5, 1.0, -0.5];

/// σ-equivalent scale the engine derives for the pattern fixture.
double _scale(KoerperSignal s) {
  final raw = 1.4826 * _amp[s]!;
  final floor = const KoerperCheckConfig().minScale[s]!;
  return math.max(raw, floor);
}

String _date(int i) {
  final d = DateTime.utc(2026, 1, 1).add(Duration(days: i));
  return '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}

double _healthy(KoerperSignal s, int i) =>
    _base[s]! + _amp[s]! * _pattern[i % 7];

/// Value at illness-direction z for signal [s].
double _atZ(KoerperSignal s, double z) =>
    _base[s]! + koerperDirection(s) * z * _scale(s);

KoerperNight _night(
  int i, {
  Map<KoerperSignal, double?> override = const {},
  Set<KoerperSignal> only = const {},
  bool markedSick = false,
  double? load,
  bool alcohol = false,
  bool vaccination = false,
  bool timeZoneChange = false,
  bool lateBedtime = false,
}) {
  double? v(KoerperSignal s) {
    if (override.containsKey(s)) return override[s];
    if (only.isNotEmpty && !only.contains(s)) return null;
    return _healthy(s, i);
  }

  return KoerperNight(
    date: _date(i),
    respRate: v(KoerperSignal.respRate),
    restingHr: v(KoerperSignal.restingHr),
    skinTempDev: v(KoerperSignal.skinTemp),
    hrvMs: v(KoerperSignal.hrv),
    spo2: v(KoerperSignal.spo2),
    bodyBatteryCharge: v(KoerperSignal.bodyBatteryCharge),
    sleepStress: v(KoerperSignal.sleepStress),
    markedSick: markedSick,
    priorDayTrainingLoad: load,
    alcohol: alcohol,
    vaccination: vaccination,
    timeZoneChange: timeZoneChange,
    lateBedtime: lateBedtime,
  );
}

List<KoerperNight> _history(int n) => [for (var i = 0; i < n; i++) _night(i)];

/// 40 healthy nights, then [tail] appended at indices 40, 41, ...
List<KoerperNight> _with(List<Map<KoerperSignal, double>> tail,
    {List<KoerperNight Function(int i, Map<KoerperSignal, double> o)>?
        custom}) {
  final out = _history(40);
  for (var k = 0; k < tail.length; k++) {
    final i = 40 + k;
    out.add(custom != null && k < custom.length
        ? custom[k](i, tail[k])
        : _night(i, override: tail[k]));
  }
  return out;
}

KoerperCheckDay _last(List<KoerperNight> nights,
        {KoerperCheckConfig config = const KoerperCheckConfig()}) =>
    koerperCheckSeries(nights, config: config).last;

/// Deterministic N(0,1) via Box–Muller over a seeded generator.
double Function() _gauss(int seed) {
  final r = math.Random(seed);
  return () {
    final u1 = 1.0 - r.nextDouble();
    final u2 = r.nextDouble();
    return math.sqrt(-2 * math.log(u1)) * math.cos(2 * math.pi * u2);
  };
}

/// Realistic noisy healthy night (independent Gaussian noise per signal).
KoerperNight _noisy(int i, double Function() g) => KoerperNight(
      date: _date(i),
      respRate: 14.5 + 0.4 * g(),
      restingHr: 54 + 1.5 * g(),
      skinTempDev: 0.15 * g(),
      hrvMs: 55 + 5 * g(),
      spo2: 96 + 0.8 * g(),
      bodyBatteryCharge: 60 + 8 * g(),
      sleepStress: 18 + 4 * g(),
    );

void main() {
  test('false alarms only widen the next nights for the named signal, capped', () {
    const s = KoerperSignal.restingHr;
    final rows = List.generate(48, (i) => _night(i));
    final prior = koerperCheckSeries(rows);
    final after = koerperCheckSeries(rows, falseAlarms: {
      for (var i = 40; i < 47; i++) _date(i): {s},
    });
    expect(after[40].toJson(), prior[40].toJson());
    double high(KoerperCheckDay d, KoerperSignal key) =>
        d.signals.firstWhere((r) => r.signal == key).rangeHigh!;
    expect(high(after[41], s) - high(prior[41], s), closeTo(_scale(s) * .1, 1e-8));
    expect(high(after.last, s) - high(prior.last, s), closeTo(_scale(s) * .3, 1e-8));
    expect(high(after.last, KoerperSignal.hrv), high(prior.last, KoerperSignal.hrv));
  });

  test('koerperCheck passes false-alarm feedback through', () {
    const s = KoerperSignal.restingHr;
    final rows = List.generate(48, (i) => _night(i));
    final feedback = {
      for (var i = 40; i < 47; i++) _date(i): {s},
    };
    final series = koerperCheckSeries(rows, falseAlarms: feedback);
    final latest = koerperCheck(rows, falseAlarms: feedback)!;
    expect(latest.toJson(), series.last.toJson());
    expect(latest.reading(s).rangeHigh,
        isNot(koerperCheck(rows)!.reading(s).rangeHigh));
    final dated = koerperCheck(rows, date: _date(44), falseAlarms: feedback)!;
    expect(dated.toJson(), series[44].toJson());
  });

  group('baseline', () {
    test('uses 28 nights and skips the 2 most recent', () {
      final day = _last(_history(41));
      final rhr = day.reading(KoerperSignal.restingHr);
      expect(rhr.state, KoerperSignalState.evaluated);
      expect(rhr.baselineNights, 28);
      expect(rhr.baselineMedian, closeTo(55, 1e-9));
      expect(rhr.scale, closeTo(_scale(KoerperSignal.restingHr), 1e-9));
    });

    test('the 2 most recent nights never enter the baseline', () {
      // Nights 38 and 39 are wildly high; the baseline for night 40 ignores
      // them, while night 41 sees night 38 only after it ages past the skip.
      final nights = _history(41)
        ..[38] = _night(38, override: {KoerperSignal.restingHr: 90})
        ..[39] = _night(39, override: {KoerperSignal.restingHr: 90});
      final series = koerperCheckSeries(nights);
      final r40 = series[40].reading(KoerperSignal.restingHr);
      expect(r40.baselineNights, 28);
      // Nights 10..37 → exactly the healthy pattern.
      expect(r40.baselineMedian, closeTo(55, 1e-9));
    });

    test('nights marked sick are excluded', () {
      // Ten sick nights inside the window with RHR 90 would drag the median
      // up if they were used.
      final nights = _history(41);
      for (var i = 15; i < 25; i++) {
        nights[i] = _night(i,
            override: {KoerperSignal.restingHr: 90}, markedSick: true);
      }
      final r = _last(nights).reading(KoerperSignal.restingHr);
      expect(r.baselineNights, 18);
      expect(r.baselineMedian, isNot(closeTo(90, 5)));
      expect(r.baselineMedian, closeTo(55, 1.0));
    });

    test('baseline is calendar based: a long gap empties the window', () {
      final nights = [..._history(30), _night(80)];
      final day = _last(nights);
      expect(day.light, KoerperLight.learning);
      expect(day.reading(KoerperSignal.restingHr).baselineNights, 0);
    });

    test('too many sick nights push a signal back into learning', () {
      final nights = _history(41);
      for (var i = 10; i < 26; i++) {
        nights[i] = _night(i, markedSick: true);
      }
      final r = _last(nights).reading(KoerperSignal.restingHr);
      expect(r.baselineNights, 12);
      expect(r.state, KoerperSignalState.learning);
    });

    test('implausible values are treated as missing', () {
      final nights = _history(40)
        ..add(_night(40, override: {
          KoerperSignal.restingHr: 400,
          KoerperSignal.hrv: double.nan,
        }));
      final day = _last(nights);
      expect(day.reading(KoerperSignal.restingHr).state,
          KoerperSignalState.missing);
      expect(day.reading(KoerperSignal.hrv).state, KoerperSignalState.missing);
    });
  });

  group('learning phase', () {
    test('nights with fewer than 14 baseline nights are learning', () {
      final series = koerperCheckSeries(_history(20));
      // Night i has i - 2 prior nights in its window (2 skipped).
      for (var i = 0; i < 16; i++) {
        expect(series[i].light, KoerperLight.learning, reason: 'night $i');
        expect(series[i].confidence, KoerperConfidence.none);
      }
      expect(series[16].light, KoerperLight.green);
      expect(series[16].reading(KoerperSignal.respRate).baselineNights, 14);
    });

    test('a single ready signal is not enough for a light', () {
      final nights = [
        for (var i = 0; i < 40; i++) _night(i, only: {KoerperSignal.restingHr}),
      ];
      expect(_last(nights).light, KoerperLight.learning);
      expect(
          _last(nights, config: const KoerperCheckConfig(minReadySignals: 1))
              .light,
          KoerperLight.green);
    });

    test('learning readings still report tonight value and partial median', () {
      final r = koerperCheckSeries(_history(10))
          .last
          .reading(KoerperSignal.restingHr);
      expect(r.state, KoerperSignalState.learning);
      expect(r.value, isNotNull);
      expect(r.baselineNights, 7);
      expect(r.z, isNull);
      expect(r.outside, isFalse);
    });
  });

  group('light rules', () {
    test('all signals inside → green with no reasons', () {
      final day = _last(_history(41));
      expect(day.light, KoerperLight.green);
      expect(day.reasons, isEmpty);
      expect(day.confidence, KoerperConfidence.high);
    });

    test('one signal slightly outside → green, but explained', () {
      final day = _last(_with([
        {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7)},
      ]));
      expect(day.light, KoerperLight.green);
      expect(day.reading(KoerperSignal.restingHr).outside, isTrue);
      expect(day.reasons.single.signal, KoerperSignal.restingHr);
      expect(day.reasons.single.kind, KoerperReasonKind.outside);
    });

    test('two signals outside → yellow', () {
      final day = _last(_with([
        {
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
          KoerperSignal.hrv: _atZ(KoerperSignal.hrv, 2.7),
        },
      ]));
      expect(day.light, KoerperLight.yellow);
      expect(day.reasons.map((r) => r.signal),
          containsAll([KoerperSignal.restingHr, KoerperSignal.hrv]));
    });

    test('three signals outside → red', () {
      final day = _last(_with([
        {
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
          KoerperSignal.hrv: _atZ(KoerperSignal.hrv, 2.7),
          KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 2.7),
        },
      ]));
      expect(day.light, KoerperLight.red);
    });

    test('three signals outside but only one strong → yellow, not red', () {
      // HRV and SpO₂ largely follow heart rate: not independent evidence.
      final day = _last(_with([
        {
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 6),
          KoerperSignal.hrv: _atZ(KoerperSignal.hrv, 6),
          KoerperSignal.spo2: _atZ(KoerperSignal.spo2, 6),
        },
      ]));
      expect(day.light, KoerperLight.yellow);
    });

    test('two strong signals above red z on one night → red', () {
      final day = _last(_with([
        {
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 3.7),
          KoerperSignal.skinTemp: _atZ(KoerperSignal.skinTemp, 3.7),
        },
      ]));
      expect(day.light, KoerperLight.red);
      final below = _last(_with([
        {
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 3.3),
          KoerperSignal.skinTemp: _atZ(KoerperSignal.skinTemp, 3.3),
        },
      ]));
      expect(below.light, KoerperLight.yellow);
    });

    test('heart rate alone never reaches red, however strong or long', () {
      for (final z in [3.0, 5.0, 10.0, 40.0]) {
        final nights = [
          ..._history(40),
          for (var k = 0; k < 7; k++)
            _night(40 + k, override: {
              KoerperSignal.restingHr:
                  (_atZ(KoerperSignal.restingHr, z)).clamp(25.0, 160.0),
              // Even with the HR-derived HRV collapsing alongside it.
              KoerperSignal.hrv: 5.0,
            }),
        ];
        for (final d in koerperCheckSeries(nights).skip(40)) {
          expect(d.rawLight, isNot(KoerperLight.red), reason: 'z=$z ${d.date}');
        }
      }
      final alone = [
        ..._history(40),
        for (var k = 0; k < 7; k++)
          _night(40 + k, override: {KoerperSignal.restingHr: 120}),
      ];
      for (final d in koerperCheckSeries(alone).skip(40)) {
        expect(d.rawLight, isNot(KoerperLight.red), reason: d.date);
      }
    });

    test('respiratory rate alone above 3.0 → yellow', () {
      final day = _last(_with([
        {KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 3.2)},
      ]));
      expect(day.light, KoerperLight.yellow);
      expect(day.reasons.first.kind, KoerperReasonKind.strongSingle);
      expect(day.reasons.first.signal, KoerperSignal.respRate);
    });

    test('temperature alone above 3.0 → yellow', () {
      final day = _last(_with([
        {KoerperSignal.skinTemp: _atZ(KoerperSignal.skinTemp, 3.2)},
      ]));
      expect(day.light, KoerperLight.yellow);
      expect(day.reasons.first.signal, KoerperSignal.skinTemp);
      expect(day.reasons.first.deltaPct, isNull,
          reason: 'skin temp is centred on 0; only absolute delta');
    });

    test('resting HR alone below red z stays green', () {
      final day = _last(_with([
        {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 3.3)},
      ]));
      expect(day.light, KoerperLight.green);
    });

    test('a strong signal alone far outside is yellow, never green', () {
      for (final s in [
        KoerperSignal.restingHr,
        KoerperSignal.respRate,
        KoerperSignal.skinTemp,
      ]) {
        for (final z in [4.51, 5.0, 12.0]) {
          final day = _last(_with([
            {s: _atZ(s, z)},
          ]));
          expect(day.light, KoerperLight.yellow, reason: '${s.name} z=$z');
          expect(day.reasons.first.kind, KoerperReasonKind.strongSingle);
        }
      }
      // RHR +17 bpm, the reviewer's example.
      final rhr17 = _last(_with([
        {KoerperSignal.restingHr: 55 + 17},
      ]));
      expect(rhr17.light, KoerperLight.yellow);
    });

    test('resting HR alone warns from loneStrongZ (4.5), not from red z', () {
      // Between red z and 4.5 a single night is explained but stays green:
      // on the Stanford data those nights added false alarms and no onset
      // the slow-rise rule had not already caught.
      final below = _last(_with([
        {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 4.4)},
      ]));
      expect(below.light, KoerperLight.green);
      expect(below.reasons.single.kind, KoerperReasonKind.outside);
      final above = _last(_with([
        {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 4.6)},
      ]));
      expect(above.light, KoerperLight.yellow);
      // The threshold is its own setting; red z is untouched by it.
      const asBefore = KoerperCheckConfig(loneStrongZ: 3.5);
      expect(asBefore.redZ, const KoerperCheckConfig().redZ);
      final legacy = _last(
          _with([
            {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 3.6)},
          ]),
          config: asBefore);
      expect(legacy.light, KoerperLight.yellow);
      // Respiratory rate and temperature keep their own, lower rule.
      final resp = _last(_with([
        {KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 3.1)},
      ]));
      expect(resp.light, KoerperLight.yellow);
    });

    test('two strong signals at red z are still red below loneStrongZ', () {
      final day = _last(_with([
        {
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 3.6),
          KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 3.6),
        },
      ]));
      expect(day.light, KoerperLight.red);
    });

    test('respiratory rate alone between 2.5 and 3.0 stays green', () {
      final day = _last(_with([
        {KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 2.8)},
      ]));
      expect(day.light, KoerperLight.green);
    });

    test('two strong signals on two consecutive nights → red', () {
      final bad = {
        KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
        KoerperSignal.skinTemp: _atZ(KoerperSignal.skinTemp, 2.7),
      };
      final series = koerperCheckSeries(_with([bad, bad]));
      expect(series[40].light, KoerperLight.yellow);
      expect(series[41].light, KoerperLight.red);
      final rhrReason = series[41]
          .reasons
          .firstWhere((r) => r.signal == KoerperSignal.restingHr);
      expect(rhrReason.nights, 2);
      expect(rhrReason.delta,
          closeTo(2.7 * _scale(KoerperSignal.restingHr), 1e-9));
    });

    test('two strong signals on non-consecutive nights stay yellow', () {
      final bad = {
        KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
        KoerperSignal.skinTemp: _atZ(KoerperSignal.skinTemp, 2.7),
      };
      final series = koerperCheckSeries(_with([bad, {}, bad]));
      expect(series[40].light, KoerperLight.yellow);
      expect(series[41].light, KoerperLight.green);
      expect(series[42].light, KoerperLight.yellow);
    });

    test('SpO₂ alone never raises the light, but confirms another signal', () {
      final alone = _last(_with([
        {KoerperSignal.spo2: _atZ(KoerperSignal.spo2, 4)},
      ]));
      expect(alone.light, KoerperLight.green);
      expect(alone.reading(KoerperSignal.spo2).outside, isTrue);

      final confirmed = _last(_with([
        {
          KoerperSignal.spo2: _atZ(KoerperSignal.spo2, 4),
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
        },
      ]));
      expect(confirmed.light, KoerperLight.yellow);
    });

    test('Body Battery and sleep stress only support', () {
      final day = _last(_with([
        {
          KoerperSignal.bodyBatteryCharge:
              _atZ(KoerperSignal.bodyBatteryCharge, 4),
          KoerperSignal.sleepStress: _atZ(KoerperSignal.sleepStress, 4),
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
        },
      ]));
      expect(day.light, KoerperLight.green);
      final supporting =
          day.reasons.where((r) => r.kind == KoerperReasonKind.supporting);
      expect(
          supporting.map((r) => r.signal),
          containsAll([
            KoerperSignal.bodyBatteryCharge,
            KoerperSignal.sleepStress,
          ]));
      // Supporting reasons are listed after the real ones.
      expect(day.reasons.first.signal, KoerperSignal.restingHr);
    });
  });

  group('direction', () {
    test('a negative overnight Body Battery change is a value, not missing',
        () {
      // 39 nights charging +40..+46, tonight the night drained 10 points.
      final nights = [
        for (var i = 0; i < 39; i++)
          _night(i, override: {
            KoerperSignal.bodyBatteryCharge: 40.0 + i % 7,
          }),
        _night(39, override: {KoerperSignal.bodyBatteryCharge: -10}),
      ];
      final day = _last(nights);
      final r = day.reading(KoerperSignal.bodyBatteryCharge);
      expect(r.state, KoerperSignalState.evaluated);
      expect(r.value, -10);
      expect(r.z, greaterThan(0));
      expect(r.outside, isTrue);
      expect(
          day.reasons.where((x) =>
              x.signal == KoerperSignal.bodyBatteryCharge &&
              x.kind == KoerperReasonKind.supporting),
          hasLength(1));
      expect(day.light, KoerperLight.green, reason: 'support only');
    });

    test('negative overnight Body Battery nights stay in the baseline', () {
      final nights = [
        for (var i = 0; i < 39; i++)
          _night(i, override: {
            KoerperSignal.bodyBatteryCharge: i.isEven ? -5.0 : 5.0,
          }),
      ];
      final r = _last(nights).reading(KoerperSignal.bodyBatteryCharge);
      expect(r.baselineNights, 28);
      expect(r.state, KoerperSignalState.evaluated);
      expect(
          KoerperNight.fromGarminDay(const GarminDayInput(
            date: '2026-07-01',
            sleepDetails: GarminSleepDetails(bodyBatteryChange: -12),
          )).bodyBatteryCharge,
          -12);
    });

    test('only the illness direction counts', () {
      // Every signal far out in the HEALTHY direction.
      final day = _last(_with([
        {
          KoerperSignal.respRate: _atZ(KoerperSignal.respRate, -4),
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, -4),
          KoerperSignal.skinTemp: _atZ(KoerperSignal.skinTemp, -4),
          KoerperSignal.hrv: _atZ(KoerperSignal.hrv, -4),
          KoerperSignal.spo2: 99.5,
          KoerperSignal.bodyBatteryCharge:
              _atZ(KoerperSignal.bodyBatteryCharge, -4),
          KoerperSignal.sleepStress: _atZ(KoerperSignal.sleepStress, -4),
        },
      ]));
      expect(day.light, KoerperLight.green);
      expect(day.reasons, isEmpty);
      for (final r in day.signals) {
        expect(r.outside, isFalse, reason: r.signal.name);
        expect(r.z, lessThan(0), reason: r.signal.name);
      }
    });

    test('an HRV rise does not count, an HRV drop does', () {
      final rise = _last(_with([
        {
          KoerperSignal.hrv: 80,
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7)
        },
      ]));
      expect(rise.reading(KoerperSignal.hrv).outside, isFalse);
      expect(rise.reading(KoerperSignal.hrv).z, lessThan(0));
      expect(rise.light, KoerperLight.green);

      final drop = _last(_with([
        {
          KoerperSignal.hrv: 35,
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7)
        },
      ]));
      expect(drop.reading(KoerperSignal.hrv).outside, isTrue);
      expect(drop.reading(KoerperSignal.hrv).deltaPct, closeTo(-30, 1e-9));
      expect(drop.light, KoerperLight.yellow);
    });

    test('directions match the specification', () {
      expect(koerperDirection(KoerperSignal.respRate), 1);
      expect(koerperDirection(KoerperSignal.restingHr), 1);
      expect(koerperDirection(KoerperSignal.skinTemp), 1);
      expect(koerperDirection(KoerperSignal.hrv), -1);
      expect(koerperDirection(KoerperSignal.spo2), -1);
      expect(koerperDirection(KoerperSignal.bodyBatteryCharge), -1);
      expect(koerperDirection(KoerperSignal.sleepStress), 1);
    });
  });

  group('missing signals', () {
    test('a night with only some signals is evaluated on those', () {
      final nights = _history(40)
        ..add(_night(40, only: {KoerperSignal.restingHr, KoerperSignal.hrv}));
      final day = _last(nights);
      expect(day.light, KoerperLight.green);
      expect(day.signalsAvailable, 2);
      expect(day.signalsTotal, 5);
      expect(day.reading(KoerperSignal.respRate).state,
          KoerperSignalState.missing);
      expect(day.coverage, closeTo(1.6 / 3.9, 1e-9));
      expect(day.confidence, KoerperConfidence.medium);
    });

    test('a night with no counting signal is noData, not green', () {
      final nights = _history(40)
        ..add(_night(40, only: {KoerperSignal.sleepStress}));
      final day = _last(nights);
      expect(day.light, KoerperLight.noData);
      expect(day.confidence, KoerperConfidence.none);
    });

    test('a user without skin temp or SpO₂ still gets red', () {
      final nights = [
        for (var i = 0; i < 40; i++)
          _night(i, override: {
            KoerperSignal.skinTemp: null,
            KoerperSignal.spo2: null,
          }),
        _night(40, override: {
          KoerperSignal.skinTemp: null,
          KoerperSignal.spo2: null,
          KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 2.7),
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
          KoerperSignal.hrv: _atZ(KoerperSignal.hrv, 2.7),
        }),
      ];
      final day = _last(nights);
      expect(day.light, KoerperLight.red);
      expect(day.signalsAvailable, 3);
      expect(day.confidence, KoerperConfidence.medium);
    });
  });

  group('slow rise (CUSUM)', () {
    test('a creeping resting HR below the range turns yellow', () {
      final zs = [1.5, 1.8, 2.0, 2.0];
      final series = koerperCheckSeries(_with([
        for (final z in zs)
          {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, z)},
      ]));
      for (var k = 0; k < 3; k++) {
        expect(series[40 + k].light, KoerperLight.green, reason: 'night $k');
        expect(
            series[40 + k].reading(KoerperSignal.restingHr).outside, isFalse);
      }
      final day = series[43];
      expect(day.light, KoerperLight.yellow);
      final reason = day.reasons.single;
      expect(reason.kind, KoerperReasonKind.slowRise);
      expect(reason.signal, KoerperSignal.restingHr);
      expect(reason.nights, 4);
      expect(series[42].reading(KoerperSignal.restingHr).cusum,
          closeTo(1.25 + 1.55 + 1.75, 1e-9));
      expect(
          day.reading(KoerperSignal.restingHr).cusum, greaterThanOrEqualTo(5));
    });

    test('a creeping HRV decline is caught when HRV is watched', () {
      final nights = _with([
        for (final z in [2.0, 2.2, 2.3])
          {KoerperSignal.hrv: _atZ(KoerperSignal.hrv, z)},
      ]);
      // Default: CUSUM watches resting HR only (validated configuration).
      expect(koerperCheckSeries(nights).last.light, KoerperLight.green);
      final series = koerperCheckSeries(nights,
          config: const KoerperCheckConfig(
              cusumSignals: {KoerperSignal.restingHr, KoerperSignal.hrv}));
      expect(series.last.light, KoerperLight.yellow);
      expect(series.last.reasons.single.kind, KoerperReasonKind.slowRise);
    });

    test('a single spike does not count as a slow rise', () {
      final series = koerperCheckSeries(_with([
        {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 8)},
        {},
        {},
      ]));
      // One night adds at most cusumZCap − k to the accumulator.
      expect(series[40].reading(KoerperSignal.restingHr).cusum,
          closeTo(3.0 - 0.25, 1e-9));
      // The spike night itself is yellow (RHR alone above red z) ...
      expect(series[40].light, KoerperLight.yellow);
      expect(series[40].reasons.map((r) => r.kind),
          isNot(contains(KoerperReasonKind.slowRise)));
      // ... but it does not turn into a slow rise afterwards.
      for (final d in series.skip(41)) {
        expect(d.light, KoerperLight.green);
      }
    });

    test('a long gap resets the accumulator', () {
      final nights = _with([
        for (final z in [1.5, 1.8])
          {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, z)},
      ])
        ..add(_night(46, override: {
          KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 1.9)
        }));
      final day = _last(nights);
      final r = day.reading(KoerperSignal.restingHr);
      // Reset: only tonight contributes.
      expect(r.cusum, closeTo(math.max(0, r.z! - 0.25), 1e-9));
      expect(r.cusum, lessThan(2));
      expect(day.light, KoerperLight.green);
    });
  });

  group('confounders', () {
    final twoOutside = {
      KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
      KoerperSignal.hrv: _atZ(KoerperSignal.hrv, 2.7),
    };
    final redNight = {
      ...twoOutside,
      KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 2.7),
    };

    test('alcohol damps yellow to green and names the cause', () {
      final day = _last(_with([
        twoOutside
      ], custom: [
        (i, o) => _night(i, override: o, alcohol: true),
      ]));
      expect(day.rawLight, KoerperLight.yellow);
      expect(day.light, KoerperLight.green);
      expect(day.damped, isTrue);
      expect(day.likelyCause, KoerperCause.alcohol);
      expect(day.reasons, isNotEmpty, reason: 'reasons survive damping');
    });

    test('vaccination damps a first red night to yellow only', () {
      final day = _last(_with([
        redNight
      ], custom: [
        (i, o) => _night(i, override: o, vaccination: true),
      ]));
      expect(day.rawLight, KoerperLight.red);
      expect(day.light, KoerperLight.yellow);
      expect(day.likelyCause, KoerperCause.vaccination);
    });

    test('red lasting 2 nights is never damped', () {
      final series = koerperCheckSeries(_with([
        redNight,
        redNight
      ], custom: [
        (i, o) => _night(i, override: o, timeZoneChange: true),
        (i, o) => _night(i, override: o, lateBedtime: true),
      ]));
      expect(series[40].light, KoerperLight.yellow);
      expect(series[40].likelyCause, KoerperCause.timeZoneChange);
      expect(series[41].rawLight, KoerperLight.red);
      expect(series[41].light, KoerperLight.red);
      expect(series[41].damped, isFalse);
      expect(series[41].likelyCause, KoerperCause.lateBedtime);
    });

    test('a hard training day relative to the personal load triggers', () {
      final nights = [
        for (var i = 0; i < 40; i++) _night(i, load: 100),
        _night(40, override: twoOutside, load: 220),
      ];
      final day = _last(nights);
      expect(day.confounders, [KoerperCause.trainingLoad]);
      expect(day.light, KoerperLight.green);
      expect(day.likelyCause, KoerperCause.trainingLoad);
    });

    test('an ordinary training day is not a confounder', () {
      final nights = [
        for (var i = 0; i < 40; i++) _night(i, load: 100),
        _night(40, override: twoOutside, load: 120),
      ];
      final day = _last(nights);
      expect(day.confounders, isEmpty);
      expect(day.light, KoerperLight.yellow);
    });

    // Mostly rest days: every third day load 80, otherwise 0. The median
    // over all days is 0, so the ratio rule used to never fire.
    double? restHeavy(int i) => i % 3 == 0 ? 80.0 : 0.0;

    test('a hard day after mostly rest days is a training confounder', () {
      final nights = [
        for (var i = 0; i < 40; i++) _night(i, load: restHeavy(i)),
        _night(40, override: twoOutside, load: 300),
      ];
      final day = _last(nights);
      expect(day.confounders, [KoerperCause.trainingLoad]);
      expect(day.likelyCause, KoerperCause.trainingLoad);
      expect(day.light, KoerperLight.green);
    });

    test('a usual session after mostly rest days is not a confounder', () {
      final nights = [
        for (var i = 0; i < 40; i++) _night(i, load: restHeavy(i)),
        _night(40, override: twoOutside, load: 100),
      ];
      final day = _last(nights);
      expect(day.confounders, isEmpty);
      expect(day.light, KoerperLight.yellow);
    });

    test('fewer training days than trainingLoadMinSessions: no ratio rule',
        () {
      // Two sessions in the window: no typical session to compare with.
      final nights = [
        for (var i = 0; i < 40; i++)
          _night(i, load: i == 20 || i == 30 ? 80.0 : 0.0),
        _night(40, override: twoOutside, load: 300),
      ];
      expect(_last(nights).confounders, isEmpty);
      expect(
          _last(nights,
                  config: const KoerperCheckConfig(trainingLoadMinSessions: 2))
              .confounders,
          [KoerperCause.trainingLoad]);
    });

    test('load without enough history needs the absolute threshold', () {
      final nights = [
        ..._history(40),
        _night(40, override: twoOutside, load: 500),
      ];
      expect(_last(nights).confounders, isEmpty);
      final abs = _last(nights,
          config: const KoerperCheckConfig(trainingLoadAbsolute: 300));
      expect(abs.confounders, [KoerperCause.trainingLoad]);
    });

    test('a confounder on a green night is listed but not blamed', () {
      final day = _last(_with([
        {}
      ], custom: [
        (i, o) => _night(i, alcohol: true),
      ]));
      expect(day.light, KoerperLight.green);
      expect(day.confounders, [KoerperCause.alcohol]);
      expect(day.likelyCause, isNull);
      expect(day.damped, isFalse);
    });
  });

  group('scenarios', () {
    test(
        'synthetic infection: resp and RHR rise over 3 nights, HRV falls → red',
        () {
      final g = _gauss(7);
      final nights = [for (var i = 0; i < 45; i++) _noisy(i, g)];
      const respUp = [0.5, 1.0, 1.6];
      const rhrUp = [2.0, 4.0, 6.0];
      const hrvDown = [0.9, 0.8, 0.7];
      for (var k = 0; k < 3; k++) {
        final h = _noisy(45 + k, g);
        nights.add(KoerperNight(
          date: h.date,
          respRate: 14.5 + respUp[k],
          restingHr: 54 + rhrUp[k],
          skinTempDev: h.skinTempDev,
          hrvMs: 55 * hrvDown[k],
          spo2: h.spo2,
          bodyBatteryCharge: h.bodyBatteryCharge,
          sleepStress: h.sleepStress,
        ));
      }
      final history = koerperCheckHistory(nights);
      final last = history.latest!;
      expect(last.light, KoerperLight.red);
      expect(last.confidence, KoerperConfidence.high);
      final signals = last.reasons.map((r) => r.signal).toSet();
      expect(
          signals,
          containsAll([
            KoerperSignal.respRate,
            KoerperSignal.restingHr,
            KoerperSignal.hrv
          ]));
      final rhr =
          last.reasons.firstWhere((r) => r.signal == KoerperSignal.restingHr);
      expect(rhr.nights, greaterThanOrEqualTo(2));
      expect(rhr.delta, closeTo(6, 1.5));
      // The detail trend shows the climb.
      final trend = history.trends[KoerperSignal.restingHr]!;
      expect(trend.points.length, 14);
      expect(trend.illnessSlopePerNight, greaterThan(0));
      expect(history.trends[KoerperSignal.hrv]!.illnessSlopePerNight,
          greaterThan(0));
      // Before the infection started, the light was not red.
      expect(history.days[44].light, isNot(KoerperLight.red));
    });

    test('noisy healthy history: no false alarm over 60 nights', () {
      // Red is the only push-worthy alarm (product rule). Over 60 simulated
      // healthy users × 60 scored nights it must never fire, and passive
      // yellow must stay near the validated ≈1 night per person-month.
      var yellow = 0;
      for (var seed = 0; seed < 60; seed++) {
        final g = _gauss(seed);
        final nights = [for (var i = 0; i < 90; i++) _noisy(i, g)];
        final evaluated = koerperCheckSeries(nights).skip(30).toList();
        expect(evaluated.length, 60);
        for (final d in evaluated) {
          expect(d.rawLight, isNot(KoerperLight.red),
              reason: 'seed $seed ${d.date}: '
                  '${d.reasons.map((r) => r.toJson())}');
          expect(d.light, anyOf(KoerperLight.green, KoerperLight.yellow));
          if (d.light == KoerperLight.yellow) yellow++;
        }
      }
      final perPersonMonth = yellow / 60 / 2;
      expect(perPersonMonth, lessThan(1.5));
    });
  });

  group('degenerate and quantized baselines', () {
    // Per signal: a constant baseline value and a grid step for a quantized
    // one (mostly v, a few v + step: SD below one step).
    const constant = {
      KoerperSignal.respRate: 14.0,
      KoerperSignal.restingHr: 58.0,
      KoerperSignal.skinTemp: 0.0,
      KoerperSignal.hrv: 50.0,
      KoerperSignal.spo2: 96.0,
      KoerperSignal.bodyBatteryCharge: 60.0,
      KoerperSignal.sleepStress: 20.0,
    };
    const step = {
      KoerperSignal.respRate: 1.0,
      KoerperSignal.restingHr: 1.0,
      KoerperSignal.skinTemp: 0.1,
      KoerperSignal.hrv: 1.0,
      KoerperSignal.spo2: 1.0,
      KoerperSignal.bodyBatteryCharge: 1.0,
      KoerperSignal.sleepStress: 1.0,
    };

    List<KoerperNight> historyWith(
        KoerperSignal s, double Function(int i) value) {
      return [
        for (var i = 0; i < 40; i++) _night(i, override: {s: value(i)}),
      ];
    }

    /// Floor the engine applies to [s] for a baseline median of [med].
    double floorOf(KoerperSignal s, double med) {
      const cfg = KoerperCheckConfig();
      final f = cfg.minScale[s]!;
      return s == KoerperSignal.hrv
          ? math.max(f, cfg.hrvMinScaleFraction * med)
          : f;
    }

    for (final s in KoerperSignal.values) {
      test('${s.name}: constant baseline is scored with one step as scale',
          () {
        final nights = historyWith(s, (_) => constant[s]!)
          ..add(_night(40, override: {
            s: constant[s]! + koerperDirection(s) * 10 * step[s]!,
          }));
        final day = _last(nights);
        final r = day.reading(s);
        final scale = math.max(floorOf(s, constant[s]!), step[s]!);
        expect(r.state, KoerperSignalState.evaluated);
        expect(r.note, isNull);
        expect(r.baselineMedian, closeTo(constant[s]!, 1e-9));
        expect(r.scale, closeTo(scale, 1e-9));
        expect(r.z, closeTo(10 * step[s]! / scale, 1e-9));
        expect(r.outside, isTrue);
      });

      test('${s.name}: constant baseline, one step tonight is not outside',
          () {
        final nights = historyWith(s, (_) => constant[s]!)
          ..add(_night(40, override: {
            s: constant[s]! + koerperDirection(s) * step[s]!,
          }));
        final r = _last(nights).reading(s);
        expect(r.state, KoerperSignalState.evaluated);
        expect(r.z, lessThanOrEqualTo(1.0 + 1e-9));
        expect(r.outside, isFalse);
      });

      test('${s.name}: quantized baseline below one step is scored', () {
        // 4 of every 7 nights at v, 3 at v + step (MAD 0, SD ≈ 0.5 step):
        // the window holds 16 nights at v and 12 at v + step.
        final nights =
            historyWith(s, (i) => constant[s]! + (i % 7 < 3 ? step[s]! : 0.0))
              ..add(_night(40, override: {
                s: constant[s]! + step[s]!,
              }));
        final r = _last(nights).reading(s);
        expect(r.state, KoerperSignalState.evaluated);
        expect(r.note, isNull);
        expect(r.scale,
            closeTo(math.max(floorOf(s, constant[s]!), step[s]!), 1e-9));
        // Grouped-data median: v − step/2 + step · 14/16.
        expect(r.baselineMedian, closeTo(constant[s]! + 0.375 * step[s]!, 1e-9));
        expect(r.outside, isFalse);
      });

      test('${s.name}: no floor and no quantum: constant baseline abstains',
          () {
        const cfg = KoerperCheckConfig(
            minScale: {}, quantum: {}, hrvMinScaleFraction: 0);
        final nights = historyWith(s, (_) => constant[s]!)
          ..add(_night(40, override: {
            s: constant[s]! + koerperDirection(s) * 10 * step[s]!,
          }));
        final day = _last(nights, config: cfg);
        final r = day.reading(s);
        expect(r.state, KoerperSignalState.abstained);
        expect(r.note, koerperDegenerateBaselineNote);
        expect(r.z, isNull);
        expect(r.outside, isFalse);
        expect(r.cusum, isNull);
        expect(day.reasons.where((x) => x.signal == s), isEmpty);
        expect(r.toJson()['note'], koerperDegenerateBaselineNote);
      });
    }

    test('constant RHR 58 and resp 14, then RHR 63 + resp 16: yellow, not red',
        () {
      List<KoerperNight> nights(double rhr) => [
            for (var i = 0; i < 40; i++)
              _night(i, override: {
                KoerperSignal.restingHr: 58,
                KoerperSignal.respRate: 14,
              }),
            _night(40, override: {
              KoerperSignal.restingHr: rhr,
              KoerperSignal.respRate: 16,
            }),
          ];
      final day = _last(nights(63));
      final rhr = day.reading(KoerperSignal.restingHr);
      final resp = day.reading(KoerperSignal.respRate);
      expect(rhr.state, KoerperSignalState.evaluated);
      expect(rhr.z, closeTo(5, 1e-9));
      expect(resp.state, KoerperSignalState.evaluated);
      expect(resp.z, closeTo(2, 1e-9));
      expect(resp.outside, isFalse);
      expect(day.rawLight, KoerperLight.yellow);

      // One bpm less (z 4) is below loneStrongZ: resting HR is the only
      // signal outside, so the night is explained but green. With the lone
      // rule at red z, as before the second validation pass, it is yellow.
      final four = _last(nights(62));
      expect(four.reading(KoerperSignal.restingHr).z, closeTo(4, 1e-9));
      expect(four.reading(KoerperSignal.restingHr).outside, isTrue);
      expect(four.rawLight, KoerperLight.green);
      expect(
          _last(nights(62), config: const KoerperCheckConfig(loneStrongZ: 3.5))
              .rawLight,
          KoerperLight.yellow);
    });

    test('resp 14 → 15 alone on a constant baseline is not yellow', () {
      final nights = [
        for (var i = 0; i < 40; i++)
          _night(i, override: {KoerperSignal.respRate: 14}),
        _night(40, override: {KoerperSignal.respRate: 15}),
      ];
      expect(_last(nights).light, KoerperLight.green);
    });

    // F1 regression: whole-unit respiration from a stable person (14, every
    // 6th night 15). It used to abstain every night, so 14 → 19 was green.
    List<KoerperNight> stableIntegerResp(double tonight) => [
          for (var i = 0; i < 39; i++)
            _night(i, override: {
              KoerperSignal.respRate: i % 6 == 0 ? 15.0 : 14.0,
            }),
          _night(39, override: {KoerperSignal.respRate: tonight}),
        ];

    test('stable whole-unit respiration 14 → 19 flags (strong single)', () {
      final day = _last(stableIntegerResp(19));
      final r = day.reading(KoerperSignal.respRate);
      expect(r.state, KoerperSignalState.evaluated);
      expect(r.scale, closeTo(1, 1e-9));
      expect(r.z, greaterThan(4));
      expect(r.outside, isTrue);
      expect(
          day.reasons.where((x) =>
              x.signal == KoerperSignal.respRate &&
              x.kind == KoerperReasonKind.strongSingle),
          hasLength(1));
      expect(day.light, KoerperLight.yellow);
    });

    test('stable whole-unit respiration without a jump stays green', () {
      for (final tonight in [14.0, 15.0]) {
        final day = _last(stableIntegerResp(tonight));
        expect(day.reading(KoerperSignal.respRate).state,
            KoerperSignalState.evaluated);
        expect(day.reading(KoerperSignal.respRate).outside, isFalse);
        expect(day.light, KoerperLight.green, reason: '$tonight');
      }
    });

    // Same for whole-bpm resting HR 48/49: +12 bpm used to abstain.
    List<KoerperNight> stableIntegerRhr(double tonight) => [
          for (var i = 0; i < 39; i++)
            _night(i, override: {
              KoerperSignal.restingHr: i % 6 == 0 ? 49.0 : 48.0,
            }),
          _night(39, override: {KoerperSignal.restingHr: tonight}),
        ];

    test('stable whole-bpm resting HR 48 → 60 flags', () {
      final day = _last(stableIntegerRhr(60));
      final r = day.reading(KoerperSignal.restingHr);
      expect(r.state, KoerperSignalState.evaluated);
      expect(r.z, greaterThan(10));
      expect(r.outside, isTrue);
      expect(day.light, KoerperLight.yellow);
    });

    test('stable whole-bpm resting HR without a jump stays green', () {
      for (final tonight in [48.0, 49.0]) {
        final day = _last(stableIntegerRhr(tonight));
        expect(day.reading(KoerperSignal.restingHr).state,
            KoerperSignalState.evaluated);
        expect(day.reading(KoerperSignal.restingHr).outside, isFalse);
        expect(day.light, KoerperLight.green, reason: '$tonight');
      }
    });

    test('quantized 58/59 RHR without a rise never alarms', () {
      final nights = [
        for (var i = 0; i < 60; i++)
          _night(i, override: {
            KoerperSignal.restingHr: i % 7 < 2 ? 59.0 : 58.0,
          }),
      ];
      for (final d in koerperCheckSeries(nights)) {
        final r = d.reading(KoerperSignal.restingHr);
        if (r.state != KoerperSignalState.evaluated) continue;
        expect(r.outside, isFalse, reason: d.date);
        expect(d.light, KoerperLight.green, reason: d.date);
        expect(d.reasons.where((x) => x.kind == KoerperReasonKind.slowRise),
            isEmpty);
      }
    });

    test('whole-bpm RHR between two grid values does not drift the CUSUM',
        () {
      // A true level near 58.4 reads 58 on 3 of 5 nights and 59 on 2. Around
      // the plain median 58 every night would average z +0.4 > k and the
      // CUSUM would climb without end; the grouped median keeps it bounded.
      final nights = [
        for (var i = 0; i < 160; i++)
          _night(i, override: {
            KoerperSignal.restingHr: i % 5 < 2 ? 59.0 : 58.0,
          }),
      ];
      final series = koerperCheckSeries(nights);
      final cusums = [
        for (final d in series)
          if (d.reading(KoerperSignal.restingHr).cusum case final c?) c,
      ];
      expect(cusums, isNotEmpty);
      expect(cusums.reduce(math.max), lessThan(2));
      final median = series.last.reading(KoerperSignal.restingHr).baselineMedian!;
      expect(median, greaterThan(58));
      expect(median, lessThan(59));
    });

    test('continuous data with integers mixed in is not mistaken for quantized',
        () {
      final day = _last(_history(41));
      for (final r in day.signals) {
        expect(r.state, KoerperSignalState.evaluated, reason: r.signal.name);
      }
    });
  });

  group('no strong signal tonight', () {
    test('only HRV and SpO₂ measured → noData, never green', () {
      final nights = _history(40)
        ..add(_night(40, only: {KoerperSignal.hrv, KoerperSignal.spo2}));
      final day = _last(nights);
      expect(day.light, KoerperLight.noData);
      expect(day.signalsAvailable, 2);
    });

    test('only SpO₂ measured → noData', () {
      final nights = _history(40)..add(_night(40, only: {KoerperSignal.spo2}));
      expect(_last(nights).light, KoerperLight.noData);
    });

    test('strong signals abstaining count as not measured', () {
      // Without floor or quantum a constant baseline has no scale at all.
      const cfg = KoerperCheckConfig(minScale: {}, quantum: {});
      final nights = [
        for (var i = 0; i < 40; i++)
          _night(i, override: {
            KoerperSignal.restingHr: 58,
            KoerperSignal.respRate: 14,
            KoerperSignal.skinTemp: 0,
          }),
      ];
      expect(koerperCheckSeries(nights, config: cfg).last.light,
          KoerperLight.noData);
    });

    test('HRV + SpO₂ both outside still warns yellow', () {
      final nights = _history(40)
        ..add(_night(40, only: {
          KoerperSignal.hrv,
          KoerperSignal.spo2,
        }, override: {
          KoerperSignal.hrv: _atZ(KoerperSignal.hrv, 3),
          KoerperSignal.spo2: _atZ(KoerperSignal.spo2, 3),
        }));
      expect(_last(nights).light, KoerperLight.yellow);
    });
  });

  group('confounded nights and streaks', () {
    final twoStrong = {
      KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, 2.7),
      KoerperSignal.skinTemp: _atZ(KoerperSignal.skinTemp, 2.7),
    };

    test('alcohol night damped, next night unchanged → not red', () {
      final series = koerperCheckSeries(_with([
        twoStrong,
        twoStrong
      ], custom: [
        (i, o) => _night(i, override: o, alcohol: true),
      ]));
      expect(series[40].rawLight, KoerperLight.yellow);
      expect(series[40].light, KoerperLight.green);
      expect(series[40].damped, isTrue);
      expect(series[41].confounders, isEmpty);
      expect(series[41].rawLight, KoerperLight.yellow);
      expect(series[41].light, KoerperLight.yellow);
    });

    test('without the confounder the same two nights are red', () {
      final series = koerperCheckSeries(_with([twoStrong, twoStrong]));
      expect(series[41].light, KoerperLight.red);
    });

    test('a confounded night does not feed the CUSUM', () {
      final zs = [1.5, 1.8, 2.0, 2.0];
      final plain = koerperCheckSeries(_with([
        for (final z in zs)
          {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, z)},
      ]));
      final withAlcohol = koerperCheckSeries(_with([
        for (final z in zs)
          {KoerperSignal.restingHr: _atZ(KoerperSignal.restingHr, z)},
      ], custom: [
        (i, o) => _night(i, override: o),
        (i, o) => _night(i, override: o, alcohol: true),
      ]));
      final c40 = withAlcohol[40].reading(KoerperSignal.restingHr).cusum!;
      final c41 = withAlcohol[41].reading(KoerperSignal.restingHr).cusum!;
      expect(c41, c40, reason: 'confounded night carries the accumulator');
      expect(plain[43].light, KoerperLight.yellow);
      expect(withAlcohol[43].rawLight, KoerperLight.green);
    });

    test('damping is explicit in toJson', () {
      final day = _last(_with([
        twoStrong
      ], custom: [
        (i, o) => _night(i, override: o, vaccination: true),
      ]));
      final j = day.toJson();
      expect(j['light'], 'green');
      expect(j['raw_light'], 'yellow');
      expect(j['damped'], isTrue);
      expect(j['likely_cause'], 'vaccination');
      final plain = _last(_with([twoStrong])).toJson();
      expect(plain['damped'], isFalse);
      expect(plain['light'], plain['raw_light']);
    });
  });

  group('duplicate dates', () {
    test('different values for one date merge independent of order', () {
      final a = _night(40, override: {
        KoerperSignal.restingHr: 60,
        KoerperSignal.respRate: null,
      });
      final b = _night(40,
          override: {
            KoerperSignal.restingHr: 64,
            KoerperSignal.respRate: 15,
          },
          alcohol: true);
      final h = _history(40);
      final ab = koerperCheckSeries([...h, a, b]);
      final ba = koerperCheckSeries([b, ...h.reversed, a]);
      expect(ab.length, 41);
      expect(ab.last.toJson(), ba.last.toJson());
      final day = ab.last;
      expect(day.reading(KoerperSignal.restingHr).value, 62);
      expect(day.reading(KoerperSignal.respRate).value, 15);
      expect(day.confounders, [KoerperCause.alcohol]);
    });

    test('three copies take the median and OR the sick flag', () {
      final h = _history(40);
      final copies = [
        _night(20, override: {KoerperSignal.restingHr: 50}),
        _night(20, override: {KoerperSignal.restingHr: 90}, markedSick: true),
        _night(20, override: {KoerperSignal.restingHr: 56}),
      ];
      final s1 = koerperCheckSeries([...h, ...copies]);
      final s2 = koerperCheckSeries([...copies.reversed, ...h]);
      // With the history's own night 20 (54.5) that is four copies:
      // median of 50, 54.5, 56, 90.
      expect(s1[20].reading(KoerperSignal.restingHr).value, 55.25);
      expect(s1.last.toJson(), s2.last.toJson());
      // The merged night is sick, so it leaves the baseline of night 39.
      expect(s1.last.reading(KoerperSignal.restingHr).baselineNights, 27);
    });
  });

  group('API', () {
    test('koerperCheck picks the latest night or a given date', () {
      final nights = _with([
        {KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 3.2)},
        {},
      ]);
      expect(koerperCheck(nights)!.date, _date(41));
      final day40 = koerperCheck(nights, date: _date(40))!;
      expect(day40.light, KoerperLight.yellow);
      expect(koerperCheck(nights, date: '2030-01-01'), isNull);
      expect(koerperCheck(const []), isNull);
    });

    test('input order and duplicates do not change the result', () {
      final nights = _with([
        {KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 3.2)},
      ]);
      final shuffled = [...nights.reversed, nights[40]];
      expect(koerperCheckSeries(shuffled).last.toJson(),
          koerperCheckSeries(nights).last.toJson());
    });

    test('a past verdict never changes when nights are appended', () {
      final g = _gauss(11);
      final nights = [for (var i = 0; i < 50; i++) _noisy(i, g)];
      final a = koerperCheckSeries(nights.sublist(0, 40));
      final b = koerperCheckSeries(nights);
      for (var i = 0; i < 40; i++) {
        expect(b[i].toJson(), a[i].toJson());
      }
    });

    test('fromGarminDay maps the nightly fields', () {
      final n = KoerperNight.fromGarminDay(
        const GarminDayInput(
          date: '2026-12-14',
          restingHr: 52,
          respRate: 14.2,
          skinTempDeltaC: 0.3,
          spo2Avg: 95,
          hrv5MinSeries: [
            GarminTimedValue(0, 40),
            GarminTimedValue(1, 50),
            GarminTimedValue(2, 60),
          ],
        ),
        alcohol: true,
      );
      expect(n.restingHr, 52);
      expect(n.respRate, 14.2);
      expect(n.skinTempDev, 0.3);
      expect(n.spo2, 95);
      expect(n.hrvMs, 50);
      expect(n.alcohol, isTrue);
      expect(n.bodyBatteryCharge, isNull);
      expect(n.sleepStress, isNull);
    });

    test('fromGarminDay reads the sleep-only support signals from details', () {
      final n = KoerperNight.fromGarminDay(
        const GarminDayInput(
          date: '2026-12-14',
          spo2Avg: 95,
          stressAvg: 33,
          sleepDetails: GarminSleepDetails(
            avgSleepStress: 14,
            bodyBatteryChange: 52,
            spo2Lowest: 89,
          ),
          dailyDetails: GarminDailyDetails(bodyBatteryCharged: 70),
        ),
      );
      expect(n.sleepStress, 14);
      expect(n.bodyBatteryCharge, 52);
      // The lowest value never replaces the nightly average.
      expect(n.spo2, 95);
    });

    test('fromGarminDay never uses all-day values as sleep signals', () {
      final n = KoerperNight.fromGarminDay(
        const GarminDayInput(
          date: '2026-12-14',
          stressAvg: 33,
          sleepDetails: GarminSleepDetails(restlessMomentsCount: 20),
          dailyDetails: GarminDailyDetails(
            bodyBatteryCharged: 70,
            bodyBatteryAtWake: 80,
          ),
        ),
      );
      expect(n.sleepStress, isNull);
      expect(n.bodyBatteryCharge, isNull);
    });

    test('explicit support arguments win over the details', () {
      final n = KoerperNight.fromGarminDay(
        const GarminDayInput(
          date: '2026-12-14',
          sleepDetails: GarminSleepDetails(
            avgSleepStress: 14,
            bodyBatteryChange: 52,
          ),
        ),
        bodyBatteryCharge: 40,
        sleepStress: 22,
      );
      expect(n.bodyBatteryCharge, 40);
      expect(n.sleepStress, 22);
    });

    test('sleep bodyBatteryChange is parsed, merged and persisted', () {
      final d = GarminSleepDetails.fromGarminJson({
        'dailySleepDTO': {'avgSleepStress': 15.0},
        'bodyBatteryChange': 48,
      })!;
      expect(d.bodyBatteryChange, 48.0);
      expect(GarminSleepDetails.fromJson(d.toJson())!.bodyBatteryChange, 48.0);
      expect(d.toCoachMetrics()['sleep_body_battery_change'], 48.0);
      expect(
          const GarminSleepDetails(avgSleepStress: 10)
              .mergedWith(d)
              .bodyBatteryChange,
          48.0);
      // Implausible values are dropped, not clamped.
      expect(
          GarminSleepDetails.fromGarminJson({'bodyBatteryChange': 140}), isNull);
    });

    test('a night series built from detailed days feeds the support signals',
        () {
      final days = [
        for (var i = 0; i < 40; i++)
          GarminDayInput(
            date: DateTime.utc(2026, 10, 1)
                .add(Duration(days: i))
                .toIso8601String()
                .substring(0, 10),
            restingHr: 52.0 + (i % 3),
            respRate: 14.0 + (i % 2) * 0.4,
            hrvNightlyMs: 55.0 + (i % 4),
            sleepDetails: GarminSleepDetails(
              avgSleepStress: 15.0 + (i % 5),
              bodyBatteryChange: 50.0 + (i % 7),
            ),
          ),
      ];
      final nights = [for (final d in days) KoerperNight.fromGarminDay(d)];
      expect(nights.every((n) => n.sleepStress != null), isTrue);
      expect(nights.every((n) => n.bodyBatteryCharge != null), isTrue);
      final json = koerperCheckSeries(nights).last.toJson();
      expect(json, isA<Map<String, dynamic>>());
    });

    test('toJson is encodable and carries the verdict', () {
      final h = koerperCheckHistory(_with([
        {KoerperSignal.respRate: _atZ(KoerperSignal.respRate, 3.2)},
      ]));
      final j = h.toJson();
      final last = (j['days'] as List).last as Map<String, dynamic>;
      expect(last['light'], 'yellow');
      expect((last['reasons'] as List).first['signal'], 'respRate');
      expect((j['trends'] as Map).keys, contains('restingHr'));
    });
  });
}
