import 'dart:convert';

import 'package:health_mcp/health_mcp.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

void main() {
  group('with 40 synced days', () {
    late Fixture f;
    setUpAll(() async {
      f = makeFixture(days: 40);
      final r = await f.service.sync(days: 40);
      expect(r['synced'], isTrue);
    });
    tearDownAll(() => f.dispose());

    test('sync writes every day and leaves no evaluation pending', () {
      expect(f.store.dates(), hasLength(40));
      expect(f.store.dates().last, '2026-12-14');
      expect(f.store.dirtyFrom, isNull);
      expect(f.store.evaluation('2026-12-14'), isNotNull);
      expect(f.source.calls.single, ('2026-11-05', '2026-12-14'));
    });

    test('get_today has recovery, sleep, strain, body battery, stress, hrv', () async {
      final t = await f.service.getToday();
      expect(t['date'], '2026-12-14');
      expect(t.containsKey('note'), isFalse);
      final rec = t['recovery'] as Map;
      expect(rec['score'], isA<num>());
      expect(rec['garmin_training_readiness'], isA<num>());
      final sleep = t['sleep'] as Map;
      expect(sleep['hours'], closeTo(7.75, 0.01));
      expect(sleep['deep_min'], 120);
      expect(sleep['garmin_quality'], 'GOOD');
      expect((t['strain'] as Map)['score'], isA<num>());
      expect((t['body_battery'] as Map)['now'], 47);
      expect((t['stress'] as Map)['qualifier'], 'BALANCED');
      expect((t['hrv'] as Map)['status'], 'BALANCED');
      expect((t['vitals'] as Map)['rhr_bpm'], isA<num>());
      // Compact: the whole answer stays small.
      expect(jsonEncode(t).length, lessThan(2500));
    });

    test('get_today falls back to the newest day when today is missing', () async {
      final late = makeFixture(days: 40, clock: () => DateTime(2026, 12, 16, 8));
      addTearDown(late.dispose);
      late.store.putDays([for (final d in f.store.range()) d]);
      final t = await late.service.getToday();
      expect(t['date'], '2026-12-14');
      expect(t['note'], contains('2026-12-16'));
    });

    test('get_day adds heart detail, percentiles and workouts', () async {
      // 2026-12-12 is a Saturday: the synthetic plan has a run on Saturdays.
      final d = await f.service.getDay('2026-12-12');
      expect(d['source'], 'garmin_connect');
      expect((d['heart'] as Map)['nocturnal_rhr_bpm'], isA<num>());
      final w = (d['workouts'] as List).single as Map;
      expect(w['sport'], 'running');
      expect(w['duration_min'], 45);
      expect(w['distance_km'], 8.1);
      expect(w['trimp'], isA<num>());
      expect(d['percentiles_of_you'], isA<Map>());
    });

    test('get_day rejects bad dates and reports missing days', () async {
      expect(() => f.service.getDay('14.12.2026'),
          throwsA(isA<HealthServiceException>()));
      final d = await f.service.getDay('2020-01-01');
      expect(d['error'], contains('No data'));
    });

    test('get_sleep lists nights and long-term sleep metrics', () async {
      final s = await f.service.getSleep(7);
      expect(s['nights'], 7);
      expect(s['avg_hours'], closeTo(7.75, 0.01));
      final first = (s['by_night'] as List).first as Map;
      expect(first['date'], '2026-12-08');
      expect(first['start'], isA<String>());
      expect(first['resp_rate'], isA<num>());
      expect(s['long_term'], isA<Map>());
    });

    test('get_workouts totals by sport', () async {
      final w = await f.service.getWorkouts(14);
      // Tuesdays and Saturdays in 2026-12-01..2026-12-14: 1, 5, 8, 12.
      expect(w['count'], 4);
      expect(w['by_sport'], {'running': 4});
      expect(w['total_hours'], 3.0);
      expect(((w['workouts'] as List).first as Map)['date'], '2026-12-12');
    });

    test('get_trend: daily series, stats and unknown metric', () async {
      final t = await f.service.getTrend('hrv', 14);
      expect(t['unit'], 'ms');
      expect((t['series'] as List), hasLength(14));
      final stats = t['stats'] as Map;
      expect(stats['n'], 14);
      expect(stats['min'], lessThanOrEqualTo(stats['max'] as num));
      expect(stats['slope_per_week'], isA<num>());
      await expectLater(f.service.getTrend('vo2max', 14),
          throwsA(isA<HealthServiceException>()));
    });

    test('get_trend switches to weekly means for long windows', () async {
      final t = await f.service.getTrend('sleep_hours', 90);
      expect(t['series_format'], '[week_monday, mean, n_days]');
      final first = (t['series'] as List).first as List;
      expect(first, hasLength(3));
    });

    test('every trend metric reads without throwing', () async {
      for (final m in trendMetrics.keys) {
        final t = await f.service.getTrend(m, 7);
        expect(t['metric'], m);
      }
    });

    test('coach_context pivots coach metrics by date', () async {
      final c = await f.service.coachContext(days: 3);
      final byDate = c['metrics_by_date'] as Map;
      expect(byDate.keys, ['2026-12-12', '2026-12-13', '2026-12-14']);
      expect((byDate['2026-12-14'] as Map)['rhr'], isA<num>());
      expect((c['sessions'] as List), hasLength(1));
      expect(c.containsKey('hypnogram'), isFalse);
      final withSeries = await f.service.coachContext(days: 1, includeSeries: true);
      expect(withSeries['hypnogram'], isNotEmpty);
      expect(withSeries['series_last_day'], isNotEmpty);
    });

    test('Körper-Check without engine falls back to analytics illness signals',
        () async {
      final k = await f.service.getKoerperCheck();
      expect(k['available'], isFalse);
      expect(k['reason'], contains('ps/koerper-check-engine'));
      expect((k['fallback'] as Map)['last_7_days'], hasLength(7));
    });

    test('status and markdown resource', () async {
      final s = f.service.status();
      expect(s['days_cached'], 40);
      expect(s['garmin_signed_in'], isTrue);
      expect(s['koerper_check_engine'], 'not available');
      final md = await f.service.todayMarkdown();
      expect(md, startsWith('# Health summary 2026-12-14'));
    });
  });

  group('sync behaviour', () {
    test('sync is spaced 30 min apart, 10 min with force, never closer', () async {
      final f = makeFixture(days: 35);
      addTearDown(f.dispose);
      await f.service.sync(days: 35);
      final again = await f.service.sync();
      expect(again['skipped'], isTrue);
      // The hard floor holds even with force.
      final tooSoon = await f.service.sync(force: true);
      expect(tooSoon['skipped'], isTrue);
      expect(tooSoon['reason'], contains('even with force'));
      expect(f.source.calls, hasLength(1));
      f.advance(const Duration(minutes: 9));
      expect((await f.service.sync(force: true))['skipped'], isTrue);
      f.advance(const Duration(minutes: 2));
      expect((await f.service.sync())['skipped'], isTrue); // 11 min < 30 min
      final forced = await f.service.sync(force: true);
      expect(forced['synced'], isTrue);
      // Incremental: two days before the newest cached day.
      expect(f.source.calls.last, ('2026-12-12', '2026-12-14'));
    });

    test('incremental sync re-evaluates only from the first changed day', () async {
      final f = makeFixture(days: 35);
      addTearDown(f.dispose);
      await f.service.sync(days: 35);
      final before = f.store.evaluation('2026-11-20');
      f.advance(const Duration(minutes: 11));
      await f.service.sync(force: true);
      expect(f.store.dirtyFrom, isNull);
      expect(f.store.evaluation('2026-11-20'), before);
    });

    test('a Garmin failure is recorded and nothing is overwritten', () async {
      final f = makeFixture(days: 35);
      addTearDown(f.dispose);
      await f.service.sync(days: 35);
      f.source.failWith = const GarminAuthException(
          'Garmin rate limit reached (HTTP 429).', statusCode: 429, isRateLimit: true);
      f.advance(const Duration(minutes: 11));
      await expectLater(f.service.sync(force: true), throwsA(isA<GarminAuthException>()));
      expect(f.store.dates(), hasLength(35));
      expect((f.store.state()['last_sync_error'] as Map)['message'], contains('429'));
      // A failed attempt counts for the floor: no retry loop against Garmin.
      expect((await f.service.sync(force: true))['skipped'], isTrue);
      expect(f.source.calls, hasLength(2));
    });

    test('a forced sync over MCP re-fetches at most 14 days', () async {
      final f = makeFixture(days: 60);
      addTearDown(f.dispose);
      await f.service.sync(days: 60, force: true, fromMcp: true);
      expect(f.source.calls.last, ('2026-12-01', '2026-12-14'));
      f.advance(const Duration(minutes: 31));
      // Unforced, or forced from the CLI, the 90-day cap applies.
      await f.service.sync(days: 60, fromMcp: true);
      expect(f.source.calls.last, ('2026-10-16', '2026-12-14'));
    });

    test('no login: sync explains how to sign in', () async {
      final f = makeFixture(days: 35);
      addTearDown(f.dispose);
      f.source.signedIn = false;
      await expectLater(
          f.service.sync(),
          throwsA(isA<HealthServiceException>()
              .having((e) => e.message, 'message', contains('import-tokens'))));
    });

    test('get_today auto-syncs a stale cache and survives a failing sync', () async {
      final f = makeFixture(days: 35, autoSyncAfter: const Duration(minutes: 60));
      addTearDown(f.dispose);
      final t = await f.service.getToday();
      expect(t['sync'], 'auto-synced');
      expect(f.source.calls, hasLength(1));

      final g = makeFixture(days: 35, autoSyncAfter: const Duration(minutes: 60));
      addTearDown(g.dispose);
      g.source.failWith = const GarminAuthException('offline', isOffline: true);
      final u = await g.service.getToday();
      expect((u['sync'] as Map)['auto_sync_failed'], 'offline');
      expect(u['error'], contains('No data'));
    });

    test('workout HR streams already cached are kept on re-sync', () async {
      final f = makeFixture(days: 35);
      addTearDown(f.dispose);
      await f.service.sync(days: 35);
      final cached = f.store.day('2026-12-12')!.input.workouts.single;
      expect(cached.hrSeries, isNotEmpty);
      // Simulate Garmin skipping the detail download (as the real client
      // does for skipActivityIds): the fake returns no HR for that workout.
      final day = f.source.byDate['2026-12-12']!;
      (day.activities.single['_details'] as Map)['activityDetailMetrics'] =
          <Map<String, Object>>[];
      f.advance(const Duration(minutes: 11));
      await f.service.sync(force: true);
      final after = f.store.day('2026-12-12')!.input.workouts.single;
      expect(after.hrSeries.length, cached.hrSeries.length);
    });
  });

  group('Körper-Check hook', () {
    test('an engine plugged in is used by get_koerper_check and get_today', () async {
      final engine = _FakeKoerper();
      final f = makeFixture(days: 35, koerper: engine);
      addTearDown(f.dispose);
      await f.service.sync(days: 35);
      final k = await f.service.getKoerperCheck(date: '2026-12-13');
      expect(k['available'], isTrue);
      expect(k['engine'], 'fake');
      expect(k['light'], 'green');
      expect(engine.lastHistoryLength, greaterThan(30));
      expect(engine.lastDate, '2026-12-13');
      final t = await f.service.getToday();
      expect(t['koerper_check'], 'green');
      expect(f.service.status()['koerper_check_engine'], 'fake');
    });
  });
}

class _FakeKoerper implements KoerperCheckEngine {
  int lastHistoryLength = 0;
  String? lastDate;
  @override
  String get name => 'fake';
  @override
  Map<String, Object?>? check(List<DayRecord> history, {String? date}) {
    lastHistoryLength = history.length;
    lastDate = date;
    return {'date': date, 'light': 'green'};
  }
}
