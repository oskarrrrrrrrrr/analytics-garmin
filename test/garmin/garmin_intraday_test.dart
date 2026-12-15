// Garmin intraday Body Battery / stress curves (`dailyStress`): parsing by
// descriptor and positional fallback, malformed rows, downsampling bounds and
// determinism, JSON round trip, carry-through without touching computed
// metrics, and a 1-year performance smoke test. Synthetic data only.

import 'dart:convert' show jsonDecode, jsonEncode;

import 'package:openstrap_analytics/garmin.dart';
import 'package:openstrap_analytics/onehz.dart' show Sex;
import 'package:test/test.dart';

const _profile = GarminProfile(sex: Sex.male, age: 35);
const _min = 60 * 1000;
const _bucket = kGarminIntradayBucketMs;
final _day0 = DateTime.utc(2026, 12, 10).millisecondsSinceEpoch;

/// Synthetic 3-min stress level (0..100) with -1 off-wrist from 02:00 to 03:00
/// and -2 activity from 18:00 to 18:45.
int _stressAt(int i) {
  final minute = i * 3;
  if (minute >= 120 && minute < 180) return -1;
  if (minute >= 1080 && minute < 1125) return -2;
  return (20 + (i * 7) % 60);
}

/// Synthetic Body Battery: charges overnight to 90, drains during the day.
int _bbAt(int i) {
  final minute = i * 3;
  if (minute < 420) return 30 + minute ~/ 7; // 30 -> 90
  return (90 - (minute - 420) ~/ 15).clamp(5, 100);
}

Map<String, dynamic> _payload({
  int dayStartMs = 0,
  int samples = 480,
  bool descriptors = true,
  bool garminBbKeys = true,
}) {
  final start = dayStartMs == 0 ? _day0 : dayStartMs;
  return {
    'userProfilePK': 1,
    'calendarDate': '2026-12-10',
    'maxStressLevel': 79,
    'avgStressLevel': 41,
    if (descriptors)
      'stressValueDescriptorsDTOList': [
        {'key': 'timestamp', 'index': 0},
        {'key': 'stressLevel', 'index': 1},
      ],
    'stressValuesArray': [
      for (var i = 0; i < samples; i++) [start + i * 3 * _min, _stressAt(i)],
    ],
    if (descriptors)
      'bodyBatteryValueDescriptorsDTOList': garminBbKeys
          ? [
              {
                'bodyBatteryValueDescriptorIndex': 0,
                'bodyBatteryValueDescriptorKey': 'timestamp',
              },
              {
                'bodyBatteryValueDescriptorIndex': 1,
                'bodyBatteryValueDescriptorKey': 'bodyBatteryStatus',
              },
              {
                'bodyBatteryValueDescriptorIndex': 2,
                'bodyBatteryValueDescriptorKey': 'bodyBatteryLevel',
              },
              {
                'bodyBatteryValueDescriptorIndex': 3,
                'bodyBatteryValueDescriptorKey': 'bodyBatteryVersion',
              },
            ]
          : [
              {'key': 'timestamp', 'index': 0},
              {'key': 'bodyBatteryStatus', 'index': 1},
              {'key': 'bodyBatteryLevel', 'index': 2},
              {'key': 'bodyBatteryVersion', 'index': 3},
            ],
    'bodyBatteryValuesArray': [
      for (var i = 0; i < samples; i++)
        [start + i * 3 * _min, 'MEASURED', _bbAt(i), 2.0],
    ],
  };
}

void _expectWellFormed(List<GarminLevelPoint> pts) {
  for (var k = 0; k < pts.length; k++) {
    expect(pts[k].level, inInclusiveRange(0, 100));
    if (k > 0) {
      expect(
        pts[k].tMs ~/ _bucket,
        greaterThan(pts[k - 1].tMs ~/ _bucket),
        reason: 'sorted, at most one point per bucket',
      );
    }
  }
}

void main() {
  group('parse dailyStress', () {
    test('with descriptors: both curves, -1/-2 counted, not plotted', () {
      final it = GarminIntraday.fromGarminDailyStressJson(_payload())!;
      // 24 h at 15 min = 96 buckets; stress loses 4 (-1) + 3 (-2) buckets.
      expect(it.bodyBattery, hasLength(96));
      expect(it.stress, hasLength(96 - 4 - 3));
      expect(it.stressUnmeasuredCount, 20);
      expect(it.stressActivityCount, 15);
      _expectWellFormed(it.bodyBattery);
      _expectWellFormed(it.stress);
      expect(it.stressSegments, hasLength(3));
      expect(it.bodyBatterySegments, hasLength(1));
      // The last point is Garmin's last raw sample (time and level).
      expect(
        it.bodyBattery.last,
        GarminLevelPoint(_day0 + 479 * 3 * _min, _bbAt(479)),
      );
      expect(it.bodyBattery.first, GarminLevelPoint(_day0, 30));
    });

    test('generic key/index descriptors read the same as Garmin keys', () {
      final a = GarminIntraday.fromGarminDailyStressJson(_payload())!;
      final b = GarminIntraday.fromGarminDailyStressJson(
        _payload(garminBbKeys: false),
      )!;
      expect(b.toJson(), a.toJson());
    });

    test('positional fallback without descriptors gives the same result', () {
      final a = GarminIntraday.fromGarminDailyStressJson(_payload())!;
      final b = GarminIntraday.fromGarminDailyStressJson(
        _payload(descriptors: false),
      )!;
      expect(b.toJson(), a.toJson());
    });

    test('descriptors with a different column order are honoured', () {
      final json = {
        'stressValueDescriptorsDTOList': [
          {'key': 'stressLevel', 'index': 0},
          {'key': 'timestamp', 'index': 1},
        ],
        'stressValuesArray': [
          [40, _day0],
          [50, _day0 + 3 * _min],
        ],
        'bodyBatteryValueDescriptorsDTOList': [
          {'key': 'bodyBatteryLevel', 'index': 0},
          {'key': 'timestamp', 'index': 3},
        ],
        'bodyBatteryValuesArray': [
          [77, 'MEASURED', 2.0, _day0],
        ],
      };
      final it = GarminIntraday.fromGarminDailyStressJson(json)!;
      expect(it.stress, [GarminLevelPoint(_day0 + 3 * _min, 50)]);
      expect(it.bodyBattery, [GarminLevelPoint(_day0, 77)]);
    });

    test('incomplete descriptors fall back to positional layout', () {
      final json = {
        'stressValueDescriptorsDTOList': [
          {'key': 'timestamp', 'index': 0},
          {'key': 'somethingElse'},
          'junk',
        ],
        'stressValuesArray': [
          [_day0, 33],
        ],
      };
      final it = GarminIntraday.fromGarminDailyStressJson(json)!;
      expect(it.stress, [GarminLevelPoint(_day0, 33)]);
      expect(it.bodyBattery, isEmpty);
    });

    test('malformed rows are skipped; strings coerced; dupes keep last', () {
      final t = _day0 + 60 * _min;
      final json = {
        'stressValuesArray': [
          null,
          'x',
          [],
          [t],
          [null, 20],
          [t, null],
          [t, 'abc'],
          [t, 101],
          [t, -3],
          [12345, 20], // seconds-scale timestamp: implausible
          [t + 6 * _min, 25],
          ['${t + 3 * _min}', '30'], // strings
          [t, 10.4], // rounded, overwritten below
          [t, 15], // duplicate timestamp: last wins
          [t + 3 * _min, -1],
        ],
        'bodyBatteryValuesArray': [
          [t, 'MEASURED'], // short row
          [t, 'MEASURED', null, 2.0],
          [t, 'MEASURED', 150, 2.0],
          [t + 3 * _min, null, '64', null],
          [t, 'MEASURED', 66, 2.0],
          {'not': 'a row'},
        ],
      };
      final it = GarminIntraday.fromGarminDailyStressJson(json)!;
      // t, t+3 and t+6 share one bucket and it is the last one: last raw
      // sample is kept.
      expect(it.stress, [GarminLevelPoint(t + 6 * _min, 25)]);
      expect(it.stressUnmeasuredCount, 1);
      expect(it.bodyBattery, [GarminLevelPoint(t + 3 * _min, 64)]);
    });

    test('unsorted input sorts; empty or junk payloads return null', () {
      final json = _payload(samples: 40);
      (json['stressValuesArray'] as List).shuffle();
      (json['bodyBatteryValuesArray'] as List).shuffle();
      final shuffled = GarminIntraday.fromGarminDailyStressJson(json)!;
      final ordered = GarminIntraday.fromGarminDailyStressJson(
        _payload(samples: 40),
      )!;
      expect(shuffled.toJson(), ordered.toJson());

      expect(GarminIntraday.fromGarminDailyStressJson(null), isNull);
      expect(GarminIntraday.fromGarminDailyStressJson({}), isNull);
      expect(
        GarminIntraday.fromGarminDailyStressJson({
          'stressValuesArray': null,
          'bodyBatteryValuesArray': 'nope',
        }),
        isNull,
      );
      expect(
        GarminIntraday.fromGarminDailyStressJson({
          'stressValuesArray': [
            [_day0, -1],
            [_day0 + 3 * _min, -2],
          ],
        }),
        isNull,
        reason: 'only unmeasured/activity samples: no curve',
      );
    });
  });

  group('downsampling', () {
    test('median bucket at bucket start, last bucket keeps last sample', () {
      final pts = [
        GarminLevelPoint(_day0, 10),
        GarminLevelPoint(_day0 + 3 * _min, 90), // spike
        GarminLevelPoint(_day0 + 6 * _min, 12),
        GarminLevelPoint(_day0 + 9 * _min, 11),
        GarminLevelPoint(_day0 + 15 * _min, 50),
        GarminLevelPoint(_day0 + 21 * _min, 55),
      ];
      expect(downsampleGarminLevels(pts), [
        GarminLevelPoint(_day0, 11), // lower median of 10, 11, 12, 90
        GarminLevelPoint(_day0 + 21 * _min, 55),
      ]);
      expect(downsampleGarminLevels(const []), isEmpty);
    });

    test('bounds: never more than one point per bucket, idempotent', () {
      for (final bucketMs in [5 * _min, _bucket, 60 * _min]) {
        final it = GarminIntraday.fromGarminDailyStressJson(
          _payload(),
          bucketMs: bucketMs,
        )!;
        expect(it.bodyBattery.length, lessThanOrEqualTo(86400000 ~/ bucketMs));
        expect(
          downsampleGarminLevels(it.bodyBattery, bucketMs: bucketMs),
          it.bodyBattery,
        );
        expect(
          downsampleGarminLevels(it.stress, bucketMs: bucketMs),
          it.stress,
        );
      }
    });

    test('deterministic across runs', () {
      final a = jsonEncode(
        GarminIntraday.fromGarminDailyStressJson(_payload()),
      );
      final b = jsonEncode(
        GarminIntraday.fromGarminDailyStressJson(_payload()),
      );
      expect(a, b);
    });

    test('segments split only at empty buckets', () {
      final pts = [
        GarminLevelPoint(_day0, 1),
        GarminLevelPoint(_day0 + _bucket, 2),
        GarminLevelPoint(_day0 + 3 * _bucket, 3),
        GarminLevelPoint(_day0 + 4 * _bucket + 7 * _min, 4),
      ];
      expect(garminCurveSegments(pts), [pts.sublist(0, 2), pts.sublist(2)]);
      expect(garminCurveSegments(const []), isEmpty);
    });
  });

  group('JSON round trip', () {
    test('toJson -> encode -> decode -> fromJson is lossless', () {
      final it = GarminIntraday.fromGarminDailyStressJson(_payload())!;
      final back = GarminIntraday.fromJson(
        jsonDecode(jsonEncode(it.toJson())) as Map,
      )!;
      expect(back.bodyBattery, it.bodyBattery);
      expect(back.stress, it.stress);
      expect(back.stressUnmeasuredCount, it.stressUnmeasuredCount);
      expect(back.stressActivityCount, it.stressActivityCount);
      expect(back.bucketMs, it.bucketMs);
      expect(back.toJson(), it.toJson());
    });

    test('fromJson validates and caps tampered entries', () {
      expect(GarminIntraday.fromJson(null), isNull);
      expect(GarminIntraday.fromJson({}), isNull);
      final it = GarminIntraday.fromJson({
        'bucket_ms': 'junk',
        'body_battery': [
          [_day0 + 3 * _min, 50],
          [_day0, 40],
          [_day0, 200],
          null,
          [_day0 + 20 * _min, 60],
        ],
        'stress': 'nope',
        'stress_unmeasured': -4,
      })!;
      expect(it.bucketMs, _bucket);
      expect(it.bodyBattery, [
        GarminLevelPoint(_day0, 40), // lower median of 40, 50
        GarminLevelPoint(_day0 + 20 * _min, 60),
      ]);
      expect(it.stress, isEmpty);
      expect(it.stressUnmeasuredCount, 0);
    });
  });

  group('bodyBatterySummary', () {
    test('curve-derived totals, current level and last time', () {
      final it = GarminIntraday(
        bodyBattery: [
          GarminLevelPoint(_day0, 30),
          GarminLevelPoint(_day0 + _bucket, 50),
          GarminLevelPoint(_day0 + 2 * _bucket, 45),
          GarminLevelPoint(_day0 + 3 * _bucket + 4 * _min, 60),
        ],
      );
      final s = bodyBatterySummary(it)!;
      expect(s.currentLevel, 60);
      expect(s.lastPointMs, _day0 + 3 * _bucket + 4 * _min);
      expect(s.charged, 35);
      expect(s.drained, 5);
      expect(s.totalsFromGarmin, isFalse);
    });

    test('prefers Garmin daily totals when both are present', () {
      final it = GarminIntraday(
        bodyBattery: [
          GarminLevelPoint(_day0, 30),
          GarminLevelPoint(_day0 + _bucket, 50),
        ],
      );
      final s = bodyBatterySummary(
        it,
        daily: const GarminDailyDetails(
          bodyBatteryCharged: 62,
          bodyBatteryDrained: 48,
        ),
      )!;
      expect((s.charged, s.drained, s.totalsFromGarmin), (62, 48, true));
      final partial = bodyBatterySummary(
        it,
        daily: const GarminDailyDetails(bodyBatteryCharged: 62),
      )!;
      expect(partial.totalsFromGarmin, isFalse);
      expect(partial.charged, 20);
    });

    test('null without Body Battery points', () {
      expect(bodyBatterySummary(null), isNull);
      expect(
        bodyBatterySummary(
          GarminIntraday(stress: [GarminLevelPoint(_day0, 20)]),
        ),
        isNull,
      );
    });
  });

  group('carry-through', () {
    GarminDayInput day({Map<String, dynamic>? dailyStress}) =>
        GarminDayInput.fromGarminConnectJson(
          date: '2026-12-10',
          summary: {'restingHeartRate': 52, 'totalSteps': 9000},
          dailyStress: dailyStress,
        );

    test('GarminDayInput and GarminDayEvaluation carry the curves', () {
      final d = day(dailyStress: _payload());
      expect(d.intraday, isNotNull);
      final ev = evaluateGarminHistory([d], profile: _profile).days.single;
      expect(ev.intraday!.toJson(), d.intraday!.toJson());
      final json = jsonDecode(jsonEncode(ev.toJson())) as Map;
      expect(
        GarminIntraday.fromJson(json['garmin_intraday'] as Map)!.toJson(),
        d.intraday!.toJson(),
      );
    });

    test('computed metrics are identical with and without curves', () {
      final withCurves = evaluateGarminHistory([
        day(dailyStress: _payload()),
      ], profile: _profile).days.single.toJson()..remove('garmin_intraday');
      final without = evaluateGarminHistory([
        day(),
      ], profile: _profile).days.single.toJson();
      expect(without.containsKey('garmin_intraday'), isFalse);
      expect(jsonEncode(withCurves), jsonEncode(without));
      expect(day().intraday, isNull);
      expect(
        day().hasObservations,
        day(dailyStress: _payload()).hasObservations,
      );
    });

    test('duplicate days: the copy reaching later wins, empty filled', () {
      // A later list entry holding only an early point (a midday fetch)
      // must not cut off the full-day curve.
      final early = GarminDayInput(
        date: '2026-12-10',
        restingHr: 52,
        intraday: GarminIntraday(stress: [GarminLevelPoint(_day0, 33)]),
      );
      final full = day(dailyStress: _payload());
      final ev = evaluateGarminHistory([
        full,
        early,
      ], profile: _profile).days.single;
      expect(ev.intraday!.stress, full.intraday!.stress);
      expect(ev.intraday!.bodyBattery, full.intraday!.bodyBattery);

      // A copy that reaches further replaces the shorter one, per curve.
      final late = GarminDayInput(
        date: '2026-12-10',
        restingHr: 52,
        intraday: GarminIntraday(
          stress: [GarminLevelPoint(_day0 + 86400000 - _min, 12)],
        ),
      );
      final ev2 = evaluateGarminHistory([
        full,
        late,
      ], profile: _profile).days.single;
      expect(ev2.intraday!.stress, late.intraday!.stress);
      expect(ev2.intraday!.bodyBattery, full.intraday!.bodyBattery);
    });
  });

  test('a payload for another calendar day is not attached', () {
    expect(
      GarminIntraday.fromGarminDailyStressJson(
        _payload(),
        expectedDate: '2026-12-11',
      ),
      isNull,
    );
    expect(
      GarminIntraday.fromGarminDailyStressJson(
        _payload(),
        expectedDate: '2026-12-10',
      ),
      isNotNull,
    );
  });

  test('descriptors naming missing columns fall back to positions', () {
    final p = _payload();
    p['stressValueDescriptorsDTOList'] = [
      {'key': 'timestamp', 'index': 0},
      {'key': 'stressLevel', 'index': 5},
    ];
    p['bodyBatteryValueDescriptorsDTOList'] = [
      {'key': 'timestamp', 'index': 0},
      {'key': 'bodyBatteryLevel', 'index': 7},
    ];
    final it = GarminIntraday.fromGarminDailyStressJson(p)!;
    expect(it.bodyBattery, hasLength(96));
    expect(it.stress, isNotEmpty);
  });

  test('performance: one year of 3-min payloads parses quickly', () {
    final payloads = [
      for (var d = 0; d < 365; d++)
        _payload(dayStartMs: _day0 - (364 - d) * 86400000),
    ];
    final sw = Stopwatch()..start();
    var points = 0;
    final cache = <String>[];
    for (final p in payloads) {
      final it = GarminIntraday.fromGarminDailyStressJson(p)!;
      points += it.bodyBattery.length + it.stress.length;
      cache.add(jsonEncode(it.toJson()));
    }
    for (final s in cache) {
      GarminIntraday.fromJson(jsonDecode(s) as Map);
    }
    sw.stop();
    expect(points, 365 * (96 + 89));
    expect(
      sw.elapsedMilliseconds,
      lessThan(10000),
      reason: 'generous budget on a busy machine',
    );
  });
}
