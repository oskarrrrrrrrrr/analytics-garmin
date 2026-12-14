import 'dart:io';

import 'package:test/test.dart';

import 'package:openstrap_analytics/garmin.dart'
    show KoerperCheckDay, KoerperConfidence, KoerperLight;
import '../../tool/illness_validation/src/engine_detector.dart';
import '../../tool/illness_validation/src/metrics.dart';
import '../../tool/illness_validation/src/model.dart';
import '../../tool/illness_validation/src/reference_detector.dart';
import '../../tool/illness_validation/src/stanford.dart';
import '../../tool/illness_validation/src/synthetic.dart';

List<NightlyFeatures> _flat(int n, double hr, {int start = 1000}) => [
      for (var d = start; d < start + n; d++)
        NightlyFeatures(day: d, restingHr: hr + (d.isEven ? 1 : -1)),
    ];

/// Detector that alerts exactly on the given days (baseline always ready).
class _FixedDetector implements IllnessDetector {
  final Set<int> alertDays;
  _FixedDetector(this.alertDays);
  @override
  String get name => 'fixed';
  @override
  List<NightVerdict> evaluate(List<NightlyFeatures> nights) => [
        for (final n in nights)
          NightVerdict(
            day: n.day,
            level: alertDays.contains(n.day)
                ? AlertLevel.yellow
                : AlertLevel.green,
            baselineReady: true,
          ),
      ];
}

/// Different alert days per participant index (for LOPO tests).
class _PerParticipant {
  final Map<int, Set<int>> days;
  _PerParticipant(this.days);
  IllnessDetector forIndex(int i) => _FixedDetector(days[i] ?? const {});
}

void main() {
  group('day numbers', () {
    test('round-trip and epoch', () {
      expect(dayNumber(1970, 1, 1), 0);
      for (final s in [
        '2020-02-29',
        '2024-12-31',
        '1999-03-01',
        '2028-06-17'
      ]) {
        expect(dayToIso(parseIsoDay(s)), s);
      }
      expect(parseIsoDay('2021-03-01') - parseIsoDay('2021-02-28'), 1);
    });
  });

  group('robust statistics', () {
    test('median and MAD', () {
      expect(median([3, 1, 2]), 2);
      expect(median([4, 1, 2, 3]), 2.5);
      expect(mad([1, 2, 3, 4, 100], 3), 1);
    });
  });

  group('reference detector', () {
    const det = ReferenceHrDetector();

    test('baseline not ready before 14 baseline nights', () {
      final v = det.evaluate(_flat(30, 60));
      // Night i has baseline nights [i-30, i-3] → ready from index 16 on.
      expect(v.take(16).every((x) => !x.baselineReady), isTrue);
      expect(v[16].baselineReady, isTrue);
      expect(v.length, 30);
    });

    test('one verdict per night, causal: future spike does not change past',
        () {
      final base = _flat(60, 60);
      final spiked = [
        ...base.take(59),
        const NightlyFeatures(day: 1059, restingHr: 90),
      ];
      final a = det.evaluate(base);
      final b = det.evaluate(spiked);
      for (var i = 0; i < 59; i++) {
        expect(b[i].level, a[i].level);
      }
      expect(b.last.level, AlertLevel.red);
    });

    test('large single-night rise → red, small → green', () {
      final nights = _flat(40, 60)
        ..add(const NightlyFeatures(day: 1040, restingHr: 61));
      expect(det.evaluate(nights).last.level, AlertLevel.green);
      nights.add(const NightlyFeatures(day: 1041, restingHr: 70));
      expect(det.evaluate(nights).last.level, AlertLevel.red);
    });

    test('sustained moderate rise accumulates through CUSUM', () {
      final nights = _flat(40, 60);
      // +1.5 bpm: z ≈ 1.5 (scale floored at 1 bpm with MAD 1·1.4826)... under
      // the z threshold, but the CUSUM crosses h/2 within a few nights.
      for (var d = 1040; d < 1046; d++) {
        nights.add(NightlyFeatures(day: d, restingHr: 62.5));
      }
      final v = det.evaluate(nights);
      expect(v[40].level, AlertLevel.green);
      expect(v.last.level.index, greaterThanOrEqualTo(AlertLevel.yellow.index));
    });

    test('sick nights are excluded from the baseline', () {
      // 40 nights at 60 bpm, then 20 sick nights at 80, then night 1060.
      // Its window [1030, 1057] holds 10 healthy + 18 sick nights. With the
      // sick nights excluded only 10 remain (< 14) → not ready. Unflagged,
      // the same nights would form a ready baseline with median 80.
      List<NightlyFeatures> build(bool flag) => [
            for (var d = 1000; d < 1040; d++)
              NightlyFeatures(day: d, restingHr: 60),
            for (var d = 1040; d < 1060; d++)
              NightlyFeatures(day: d, restingHr: 80, sick: flag),
            const NightlyFeatures(day: 1060, restingHr: 80),
          ];
      expect(det.evaluate(build(true)).last.baselineReady, isFalse);
      final unflagged = det.evaluate(build(false)).last;
      expect(unflagged.baselineReady, isTrue);
      expect(unflagged.score, 0);
    });

    test('the two most recent nights are excluded from the baseline', () {
      // 14 nights at 60, then two at 90. Night 1016's window is [1000, 1013]
      // → exactly 14 nights, all at 60, so z = 30 (scale floored at 1 bpm).
      // Were nights 1014/1015 included, the window would not change the
      // median, but readiness proves the window boundary: drop one early
      // night and the baseline is no longer ready.
      final nights = [
        for (var d = 1000; d < 1014; d++)
          NightlyFeatures(day: d, restingHr: 60),
        const NightlyFeatures(day: 1014, restingHr: 90),
        const NightlyFeatures(day: 1015, restingHr: 90),
        const NightlyFeatures(day: 1016, restingHr: 90),
      ];
      final v = det.evaluate(nights).last;
      expect(v.baselineReady, isTrue);
      expect(v.score, 30);
      expect(det.evaluate(nights.sublist(1)).last.baselineReady, isFalse);
    });
  });

  group('metrics', () {
    Participant sick(int onset) => Participant(
          id: 's',
          nights: _flat(120, 60),
          onsets: [onset],
          healthy: false,
        );

    test('hit and lead time inside [-7,+3]', () {
      final r = evaluate([sick(1060)], _FixedDetector({1057, 1058}));
      expect(r.evaluableOnsets, 1);
      expect(r.hits, 1);
      expect(r.leadDays, [3]);
    });

    test('alert outside the window is a miss and a false alarm', () {
      final r = evaluate([sick(1060)], _FixedDetector({1040, 1064}));
      expect(r.hits, 0);
      expect(r.positiveFalseAlarms, 1); // 1040; 1064 is inside illness window
    });

    test('false alarms count run starts per person-month', () {
      final healthy = Participant(
          id: 'h', nights: _flat(61, 60), onsets: const [], healthy: true);
      final r = evaluate([healthy], _FixedDetector({1010, 1011, 1012, 1030}));
      expect(r.healthyFalseAlarms, 2);
      expect(r.healthyFaPerMonth, closeTo(2 / (61 / daysPerMonth), 1e-9));
    });

    test('labelled-ill participant without a date is skipped', () {
      final p = Participant(
          id: 'x', nights: _flat(60, 60), onsets: const [], healthy: false);
      final r = evaluate([p], _FixedDetector({1030}));
      expect(r.participants, 0);
      expect(r.healthyNights + r.positiveNights, 0);
    });
  });

  group('chance baseline', () {
    Participant sick(int onset) => Participant(
        id: 's', nights: _flat(200, 60), onsets: [onset], healthy: false);

    test('always-alerting detector has zero lift', () {
      final all = {for (var d = 1000; d < 1200; d++) d};
      final c = chanceBaseline([sick(1100)], _FixedDetector(all),
          permutations: 50, bootstrap: 100);
      expect(c.episodes, 1);
      expect(c.observed, 1);
      expect(c.chance, 1);
      expect(c.lift, 0);
    });

    test('alert only near onset has lift 1, deterministic', () {
      final c = chanceBaseline([sick(1100)], _FixedDetector({1098}),
          permutations: 50, bootstrap: 100);
      expect(c.lift, 1);
      expect(c.leadDays, [2]);
      final again = chanceBaseline([sick(1100)], _FixedDetector({1098}),
          permutations: 50, bootstrap: 100);
      expect(again.chance, c.chance);
    });

    test('fresh mode ignores a run that began before the window', () {
      // Run 1090..1095 starts before the window [1093, 1103].
      final run = {for (var d = 1090; d <= 1095; d++) d};
      final any = chanceBaseline([sick(1100)], _FixedDetector(run),
          permutations: 20, bootstrap: 20);
      final fresh = chanceBaseline([sick(1100)], _FixedDetector(run),
          fresh: true, permutations: 20, bootstrap: 20);
      expect(any.leadDays, [7]);
      expect(fresh.observed, 0);
      // A second run starting inside the window counts in fresh mode.
      final fresh2 = chanceBaseline(
          [sick(1100)], _FixedDetector({...run, 1099}),
          fresh: true, permutations: 20, bootstrap: 20);
      expect(fresh2.leadDays, [1]);
    });
  });

  group('engine adapter mapping', () {
    test('NightlyFeatures → KoerperNight', () {
      final k = toEngineNight(NightlyFeatures(
          day: parseIsoDay('2024-03-05'),
          restingHr: 55,
          respiratoryRate: 14.5,
          skinTempDelta: 0.3,
          hrv: 48,
          spo2: 96,
          sick: true));
      expect(k.date, '2024-03-05');
      expect([k.restingHr, k.respRate, k.skinTempDev, k.hrvMs, k.spo2],
          [55, 14.5, 0.3, 48, 96]);
      expect(k.markedSick, isTrue);
    });

    test('KoerperLight → NightVerdict', () {
      NightVerdict v(KoerperLight? l) => fromEngineDay(
          7,
          l == null
              ? null
              : KoerperCheckDay(
                  date: 'x',
                  light: l,
                  rawLight: l,
                  signals: const [],
                  reasons: const [],
                  confounders: const [],
                  likelyCause: null,
                  damped: false,
                  signalsAvailable: 0,
                  signalsTotal: 5,
                  coverage: 0,
                  confidence: KoerperConfidence.values.first,
                  score: 0));
      expect(v(KoerperLight.learning).baselineReady, isFalse);
      expect(v(KoerperLight.noData).baselineReady, isFalse);
      expect(v(null).baselineReady, isFalse);
      expect(v(KoerperLight.green).level, AlertLevel.green);
      expect(v(KoerperLight.yellow).level, AlertLevel.yellow);
      expect(v(KoerperLight.red).level, AlertLevel.red);
      expect(v(KoerperLight.red).baselineReady, isTrue);
    });

    test('the real engine scores a night per input and learns first', () {
      final v = const EngineDetector().evaluate(_flat(3, 60));
      expect(v, hasLength(3));
      expect(v.every((n) => !n.baselineReady), isTrue,
          reason: 'three nights are not a baseline');
    });
  });

  group('review fixes', () {
    Participant sick(int onset, {int n = 200}) => Participant(
        id: 's', nights: _flat(n, 60), onsets: [onset], healthy: false);

    test('a missing night inside an alert run does not split it', () {
      final nights = _flat(60, 60, start: 1000)
        ..removeWhere((n) => n.day == 1032);
      final healthy =
          Participant(id: 'h', nights: nights, onsets: const [], healthy: true);
      final r = evaluate([healthy], _FixedDetector({1030, 1031, 1033, 1034}));
      expect(r.healthyFalseAlarms, 1);
      // A scored green night in between does split it.
      final r2 = evaluate([healthy], _FixedDetector({1030, 1031, 1034}));
      expect(r2.healthyFalseAlarms, 2);
      // A gap of three missing nights is not bridged.
      final gappy = _flat(60, 60)
        ..removeWhere((n) => n.day >= 1032 && n.day <= 1034);
      final r3 = evaluate([
        Participant(id: 'g', nights: gappy, onsets: const [], healthy: true)
      ], _FixedDetector({1031, 1035}));
      expect(r3.healthyFalseAlarms, 2);
    });

    test('a run starting at -8 is a hit, not also a false alarm', () {
      final r = evaluate([sick(1100)], _FixedDetector({1092, 1093, 1094}));
      expect(r.hits, 1);
      expect(r.freshHits, 0);
      expect(r.positiveFalseAlarms, 0);
    });

    test('early = run start in [-7, -1]', () {
      expect(evaluate([sick(1100)], _FixedDetector({1097})).earlyHits, 1);
      expect(evaluate([sick(1100)], _FixedDetector({1100})).earlyHits, 0);
    });

    test('Wilson interval', () {
      final (lo, hi) = wilson(31, 40);
      expect(lo, closeTo(0.6246, 1e-3));
      expect(hi, closeTo(0.8762, 1e-3));
      final (lo0, hi0) = wilson(0, 10);
      expect(lo0, closeTo(0, 1e-12));
      expect(hi0, closeTo(0.2775, 1e-3));
    });

    test('LOPO evaluates each participant with a cell chosen without it', () {
      // Two cells; cell B is perfect on participant 0 only, so in-sample it
      // wins, but the fold that holds out participant 0 must pick cell A.
      final ps = [sick(1100), sick(1100), sick(1100)];
      final a = participantStats(ps, _FixedDetector({1099}),
          alertAt: AlertLevel.yellow);
      final bDet = _PerParticipant({
        0: {1099}
      });
      final b = [
        for (var i = 0; i < 3; i++)
          participantStat(ps[i], bDet.forIndex(i), AlertLevel.yellow),
      ];
      // Make A worse in aggregate: only participant 1 and 2 are hits under A,
      // participant 0 is not.
      final a2 = [
        participantStat(ps[0], _FixedDetector({}), AlertLevel.yellow),
        a[1],
        a[2],
      ];
      final res = leaveOneParticipantOut([GridCell('A', a2), GridCell('B', b)],
          faCap: 100);
      expect(res.inSampleChoice, 'A'); // 2/3 vs 1/3
      expect(res.heldOut.length, 3);
      expect(res.chosenCount['A'], 3);
      expect(aggregate(res.heldOut).hits, 2);
    });

    test('overlapping HR files are deduplicated by timestamp', () {
      final dir = Directory.systemTemp.createTempSync('illness_dedupe');
      addTearDown(() => dir.deleteSync(recursive: true));
      // 40 minutes asleep 01:00–01:40, present in BOTH files (identical
      // samples). Deduplicated that is 40 distinct minutes < 60 → no night.
      final hr = StringBuffer('"user","datetime","heartrate"\n');
      for (var m = 0; m < 40; m++) {
        hr.writeln(
            '"CCCCCCC","2024-02-02 01:${m.toString().padLeft(2, '0')}:00",52');
      }
      File('${dir.path}/CCCCCCC_hr.csv').writeAsStringSync(hr.toString());
      File('${dir.path}/CCCCCCC_hr_longterm.csv')
          .writeAsStringSync(hr.toString());
      File('${dir.path}/CCCCCCC_1_hr.csv').writeAsStringSync(hr.toString());
      File('${dir.path}/CCCCCCC_sleep.csv')
          .writeAsStringSync('"user","datetime","stage_duration","stage"\n'
              '"CCCCCCC","2024-02-02 01:00:00",3600,"deep"\n');
      final g = groupFiles(dir);
      expect(g['CCCCCCC']!['hr']!.length, 3);
      expect(extractParticipant('CCCCCCC', g['CCCCCCC']!), isEmpty);
      // 15-s samples over 70 minutes = 280 samples but 70 distinct minutes;
      // the per-minute median must not be skewed by sampling rate.
      final lt = StringBuffer('"user","datetime","heartrate"\n');
      for (var s = 0; s < 70 * 60; s += 15) {
        final m = s ~/ 60;
        final t =
            '2024-02-03 0${1 + m ~/ 60}:${(m % 60).toString().padLeft(2, '0')}:'
            '${(s % 60).toString().padLeft(2, '0')}';
        lt.writeln('"CCCCCCC","$t",${s % 60 == 0 ? 60 : 50}');
      }
      File('${dir.path}/CCCCCCC_hr_longterm.csv')
          .writeAsStringSync(lt.toString());
      File('${dir.path}/CCCCCCC_sleep.csv')
          .writeAsStringSync('"user","datetime","stage_duration","stage"\n'
              '"CCCCCCC","2024-02-03 01:00:00",4200,"light"\n');
      final rows = extractParticipant('CCCCCCC', groupFiles(dir)['CCCCCCC']!);
      expect(rows.single.samples, 70); // distinct minutes
      expect(rows.single.rhr, 52.5); // mean of 60,50,50,50 per minute
    });

    test('readNights rejects duplicate (participant, day) rows', () {
      final dir = Directory.systemTemp.createTempSync('illness_dup');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/n.csv')
        ..writeAsStringSync('participant,night,rhr,source,minutes\n'
            'A,2024-01-01,50,sleep,90\nA,2024-01-01,51,sleep,90\n');
      expect(() => readNights(f), throwsFormatException);
    });

    test('sick flag covers onset..+21, not the pre-onset nights', () {
      final nights = {'A': _flat(80, 60)};
      final ps = buildParticipants(nights, {
        'A': [1040]
      });
      final sickDays = [
        for (final n in ps.single.nights)
          if (n.sick) n.day
      ];
      expect(sickDays.first, 1040);
      expect(sickDays.last, 1040 + illnessAfter);
    });
  });

  group('synthetic end-to-end', () {
    test('reference detector finds most synthetic illnesses', () {
      final cohort = syntheticCohort();
      final r = evaluate(cohort, const ReferenceHrDetector(),
          alertAt: AlertLevel.red);
      expect(r.evaluableOnsets, 40);
      expect(r.hitRate, greaterThan(0.7));
      expect(r.healthyFaPerMonth, lessThan(1.5));
      expect(r.healthyFaPerMonth, isNot(isNaN));
    });

    test('deterministic for a fixed seed', () {
      final a = evaluate(syntheticCohort(), const ReferenceHrDetector());
      final b = evaluate(syntheticCohort(), const ReferenceHrDetector());
      expect(a.hits, b.hits);
      expect(a.healthyFalseAlarms, b.healthyFalseAlarms);
    });
  });

  group('Stanford extraction', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('illness_val'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('sleep-window median, low-step fallback, labels', () {
      final hr = StringBuffer('"user","datetime","heartrate"\n');
      final steps = StringBuffer('"user","datetime","steps"\n');
      // Night ending 2024-01-02: asleep 23:00–01:00 at 50 bpm.
      for (var m = 0; m < 120; m++) {
        final h = (23 + m ~/ 60) % 24;
        final day = h == 23 ? '01' : '02';
        final t = '2024-01-$day ${h.toString().padLeft(2, '0')}:'
            '${(m % 60).toString().padLeft(2, '0')}:00';
        hr.writeln('"AAAAAAA","$t",${m == 0 ? 90 : 50}');
      }
      // Night ending 2024-01-03: no sleep log, 02:00–04:00 at 55 bpm, and
      // 30 minutes of walking at 03:00 with HR 100 that must be dropped.
      for (var m = 0; m < 120; m++) {
        final h = 2 + m ~/ 60;
        final t = '2024-01-03 0$h:${(m % 60).toString().padLeft(2, '0')}:00';
        final walking = h == 3 && m % 60 < 30;
        hr.writeln('"AAAAAAA","$t",${walking ? 100 : 55}');
        steps.writeln('"AAAAAAA","$t",${walking ? 80 : 0}');
      }
      File('${dir.path}/AAAAAAA_hr.csv').writeAsStringSync(hr.toString());
      File('${dir.path}/AAAAAAA_steps.csv').writeAsStringSync(steps.toString());
      File('${dir.path}/AAAAAAA_sleep.csv')
          .writeAsStringSync('"user","datetime","stage_duration","stage"\n'
              '"AAAAAAA","2024-01-01 23:00:00",7200,"light"\n');

      final groups = groupFiles(dir);
      expect(groups.keys, ['AAAAAAA']);
      final rows = extractParticipant('AAAAAAA', groups['AAAAAAA']!);
      expect(rows.length, 2);
      expect(rows[0].source, 'sleep');
      expect(dayToIso(rows[0].day), '2024-01-02');
      expect(rows[0].rhr, 50);
      expect(rows[1].source, 'lowstep');
      expect(rows[1].rhr, 55);

      final nightsFile = File('${dir.path}/nights.csv');
      writeNights(nightsFile, rows);
      final nights = readNights(nightsFile);
      expect(nights['AAAAAAA']!.length, 2);

      final labels = File('${dir.path}/labels.csv')
        ..writeAsStringSync('participant,category,kind,date\n'
            'AAAAAAA,COVID-19,symptom,2024-01-10\n'
            'AAAAAAA,COVID-19,diagnosis,2024-01-12\n'
            'BBBBBBB,Other Illness,none,\n');
      final l = readLabels(labels);
      expect(l['AAAAAAA'], [parseIsoDay('2024-01-10')]);
      expect(l['BBBBBBB'], isEmpty);
      final ps = buildParticipants(nights, l);
      expect(ps.single.healthy, isFalse);
    });
  });
}
