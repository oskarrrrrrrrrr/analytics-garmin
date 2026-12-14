import 'dart:convert';
import 'dart:io';

import 'package:health_mcp/health_mcp.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'support/synthetic_garmin.dart';

const _tokens = GarminTokens(
  diToken: 'access-1',
  diRefreshToken: 'refresh-1',
  diClientId: 'GARMIN_CONNECT_MOBILE_ANDROID_DI',
);

/// Fake connectapi.garmin.com serving [days]; [override] can intercept.
MockClient fakeGarmin(
  List<SyntheticDay> days, {
  http.Response? Function(http.Request req)? override,
  List<http.Request>? log,
}) {
  final byDate = {for (final d in days) d.date: d};
  return MockClient((req) async {
    log?.add(req);
    final o = override?.call(req);
    if (o != null) return o;
    final p = req.url.path;
    final q = req.url.queryParameters;
    http.Response json(Object? body) => http.Response(jsonEncode(body), 200);
    if (p.endsWith('/oauth/token')) {
      return json({'access_token': 'access-2', 'refresh_token': 'refresh-2', 'expires_in': 3600});
    }
    if (p == '/userprofile-service/socialProfile') return json({'displayName': 'user-x'});
    if (p == '/userprofile-service/userprofile/user-settings') {
      return json({'userData': {'gender': 'MALE', 'weight': 75000, 'height': 180, 'birthDate': '1990-06-01'}});
    }
    if (p == '/device-service/deviceregistration/devices') {
      return json([{'productDisplayName': 'Forerunner 965'}]);
    }
    if (p == '/activitylist-service/activities/search/activities') {
      return json([
        for (final d in days)
          if (d.date.compareTo(q['startDate']!) >= 0 && d.date.compareTo(q['endDate']!) <= 0)
            for (final a in d.activities) {...a}..remove('_details'),
      ]);
    }
    final detail = RegExp(r'^/activity-service/activity/(\d+)/details$').firstMatch(p);
    if (detail != null) {
      for (final d in days) {
        for (final a in d.activities) {
          if (a['activityId'].toString() == detail[1]) return json(a['_details']);
        }
      }
      return http.Response('', 404);
    }
    String? date = q['calendarDate'] ?? q['date'];
    date ??= RegExp(r'(\d{4}-\d{2}-\d{2})$').firstMatch(p)?[1];
    final d = byDate[date];
    if (d == null) return http.Response('', 404);
    if (p.startsWith('/usersummary-service/usersummary/daily/')) return json(d.summary);
    if (p.startsWith('/wellness-service/wellness/dailyHeartRate/')) return json(d.heartRates);
    if (p.startsWith('/hrv-service/hrv/')) return json(d.hrv);
    if (p.startsWith('/wellness-service/wellness/dailySleepData/')) return json(d.sleep);
    if (p.startsWith('/wellness-service/wellness/daily/respiration/')) return json(d.respiration);
    if (p.startsWith('/metrics-service/metrics/trainingreadiness/')) return json([d.trainingReadiness]);
    return http.Response('', 404);
  });
}

GarminConnectClient client(MockClient http, MemoryTokenStore store) => GarminConnectClient(
      store: store,
      httpClient: http,
      retryDelay: (_) async {},
      clock: () => DateTime(2026, 12, 14, 9),
    );

void main() {
  final days = syntheticDays(endDate: '2026-12-14', days: 5);

  group('token import', () {
    test('verifies against Garmin, then stores with the display name', () async {
      final store = MemoryTokenStore();
      final c = client(fakeGarmin(days), store);
      final meta = await c.importTokenJson(jsonEncode(_tokens.toJson()));
      expect(meta.watchModel, 'Forerunner 965');
      expect(store.read()!.displayName, 'user-x');
      expect(store.read()!.diToken, 'access-1');
      expect(c.signedIn, isTrue);
    });

    test('rejects malformed JSON without touching the store', () async {
      final store = MemoryTokenStore();
      final c = client(fakeGarmin(days), store);
      await expectLater(c.importTokenJson('{"di_token": "x"}'), throwsA(isA<GarminAuthException>()));
      expect(store.read(), isNull);
    });

    test('a token Garmin rejects is not stored', () async {
      final store = MemoryTokenStore();
      final c = client(
          fakeGarmin(days,
              override: (r) => r.url.path.endsWith('/oauth/token')
                  ? http.Response('{"error":"invalid_grant"}', 400)
                  : http.Response('', 401)),
          store);
      await expectLater(c.importTokenJson(jsonEncode(_tokens.toJson())),
          throwsA(isA<GarminAuthException>()));
      expect(store.read(), isNull);
    });
  });

  group('refresh', () {
    test('401 triggers one refresh; the rotated token is persisted and used', () async {
      final store = MemoryTokenStore(_tokens);
      final log = <http.Request>[];
      var first = true;
      final c = client(
          fakeGarmin(days, log: log, override: (r) {
            if (r.url.path == '/userprofile-service/socialProfile' && first) {
              first = false;
              return http.Response('', 401);
            }
            return null;
          }),
          store);
      await c.fetchUserMeta(strictAuth: true);
      expect(store.read()!.diToken, 'access-2');
      expect(store.read()!.diRefreshToken, 'refresh-2');
      final refresh = log.firstWhere((r) => r.url.path.endsWith('/oauth/token'));
      expect(refresh.bodyFields['grant_type'], 'refresh_token');
      expect(refresh.bodyFields['refresh_token'], 'refresh-1');
      final retried = log.lastWhere((r) => r.url.path == '/userprofile-service/socialProfile');
      expect(retried.headers['Authorization'], 'Bearer access-2');
    });

    test('an expiring token is refreshed before the request', () async {
      final expiring = GarminTokens(
        diToken: 'access-1',
        diRefreshToken: 'refresh-1',
        diClientId: 'GARMIN_CONNECT_MOBILE_ANDROID_DI',
        expiresAtSec: DateTime(2026, 12, 14, 9).millisecondsSinceEpoch ~/ 1000 + 30,
      );
      final store = MemoryTokenStore(expiring);
      final log = <http.Request>[];
      await client(fakeGarmin(days, log: log), store).fetchUserMeta();
      expect(log.first.url.path, endsWith('/oauth/token'));
      expect(store.read()!.diToken, 'access-2');
    });

    test('a refused refresh says how to sign in again', () async {
      final store = MemoryTokenStore(_tokens);
      final c = client(
          fakeGarmin(days,
              override: (r) => r.url.path.endsWith('/oauth/token')
                  ? http.Response('', 401)
                  : http.Response('', 401)),
          store);
      await expectLater(
          c.fetchUserMeta(strictAuth: true),
          throwsA(isA<GarminAuthException>()
              .having((e) => e.message, 'message', contains('import-tokens'))));
    });
  });

  group('fetchRange', () {
    test('builds one DayRecord per day with workouts, HR stream and extras', () async {
      final store = MemoryTokenStore(_tokens);
      final res = await client(fakeGarmin(days), store).fetchRange('2026-12-10', '2026-12-14');
      expect([for (final d in res.days) d.date],
          ['2026-12-10', '2026-12-11', '2026-12-12', '2026-12-13', '2026-12-14']);
      final sat = res.days[2];
      expect(sat.input.workouts.single.sport, 'running');
      expect(sat.input.workouts.single.hrSeries, isNotEmpty);
      expect(sat.extras['hrv_status'], 'BALANCED');
      expect(sat.extras['body_battery_now'], 47);
      expect(sat.extras['training_readiness_level'], 'MODERATE');
      expect(sat.input.sleep!.effectiveSleepSec, greaterThan(7 * 3600));
      expect(res.diagnostics.daysReceived, 5);
      expect(res.diagnostics.workoutsFetched, 1);
      expect(res.meta.ageYears, 36);
      expect(res.meta.weightKg, 75);
    });

    test('skipActivityIds avoids re-downloading a cached workout stream', () async {
      final log = <http.Request>[];
      await client(fakeGarmin(days, log: log), MemoryTokenStore(_tokens))
          .fetchRange('2026-12-12', '2026-12-12', skipActivityIds: {'1002'});
      expect(log.where((r) => r.url.path.contains('/details')), isEmpty);
    });

    test('one failing stream is a partial error, the day still syncs', () async {
      final res = await client(
              fakeGarmin(days,
                  override: (r) => r.url.path.startsWith('/hrv-service/')
                      ? http.Response('', 500)
                      : null),
              MemoryTokenStore(_tokens))
          .fetchRange('2026-12-13', '2026-12-14');
      expect(res.days, hasLength(2));
      expect(res.diagnostics.partialErrors, contains('hrv@2026-12-13:http_500'));
      expect(res.days.first.input.hrvNightlyMs, isNull);
    });

    test('rate limit aborts the whole fetch', () async {
      final c = client(
          fakeGarmin(days,
              override: (r) => r.url.path.startsWith('/wellness-service/wellness/dailySleepData')
                  ? http.Response('', 429)
                  : null),
          MemoryTokenStore(_tokens));
      await expectLater(c.fetchRange('2026-12-13', '2026-12-14'),
          throwsA(isA<GarminAuthException>().having((e) => e.isRateLimit, 'rate limit', isTrue)));
    });

    test('every endpoint failing for a day aborts instead of writing an empty day', () async {
      final c = client(
          fakeGarmin(days,
              override: (r) => r.url.path.contains('2026-12-14') ||
                      r.url.queryParameters.values.contains('2026-12-14')
                  ? http.Response('', 503)
                  : null),
          MemoryTokenStore(_tokens));
      await expectLater(c.fetchRange('2026-12-14', '2026-12-14'),
          throwsA(isA<GarminAuthException>().having((e) => e.isServerError, 'server', isTrue)));
    });

    test('requests are spaced out, never sent back to back', () async {
      final waits = <Duration>[];
      var requests = 0;
      final c = GarminConnectClient(
        store: MemoryTokenStore(_tokens),
        httpClient: fakeGarmin(days, override: (_) {
          requests++;
          return null;
        }),
        retryDelay: (d) async => waits.add(d),
        clock: () => DateTime(2026, 12, 14, 9), // frozen: every gap is the full spacing
      );
      await c.fetchRange('2026-12-13', '2026-12-14');
      expect(requests, greaterThan(10));
      expect(waits, hasLength(requests - 1));
      expect(waits, everyElement(const Duration(milliseconds: 250)));
    });

    test('a short Retry-After is waited out, a long one aborts without retrying', () async {
      Future<(List<Duration>, int, Object?)> run(String retryAfter) async {
        final waits = <Duration>[];
        var sleepCalls = 0;
        final c = GarminConnectClient(
          store: MemoryTokenStore(_tokens),
          httpClient: fakeGarmin(days, override: (r) {
            if (!r.url.path.startsWith('/wellness-service/wellness/dailySleepData')) return null;
            sleepCalls++;
            return http.Response('', 429, headers: {'retry-after': retryAfter});
          }),
          retryDelay: (d) async => waits.add(d),
          clock: () => DateTime(2026, 12, 14, 9),
          requestSpacing: Duration.zero,
        );
        Object? err;
        try {
          await c.fetchRange('2026-12-14', '2026-12-14');
        } catch (e) {
          err = e;
        }
        return (waits, sleepCalls, err);
      }

      final (shortWaits, shortCalls, shortErr) = await run('3');
      expect(shortWaits, [const Duration(seconds: 3), const Duration(seconds: 3)]);
      expect(shortCalls, 3); // first try + 2 retries
      expect(shortErr, isA<GarminAuthException>());

      final (longWaits, longCalls, longErr) = await run('120');
      expect(longWaits, isEmpty);
      expect(longCalls, 1);
      expect(longErr, isA<GarminAuthException>().having((e) => e.isRateLimit, 'rate limit', isTrue));
    });

    test('a 503 with a long Retry-After stops the sync like a rate limit', () async {
      var calls = 0;
      final c = GarminConnectClient(
        store: MemoryTokenStore(_tokens),
        httpClient: fakeGarmin(days, override: (r) {
          if (!r.url.path.startsWith('/hrv-service/')) return null;
          calls++;
          return http.Response('', 503, headers: {'retry-after': '3600'});
        }),
        retryDelay: (_) async {},
        clock: () => DateTime(2026, 12, 14, 9),
      );
      await expectLater(c.fetchRange('2026-12-14', '2026-12-14'),
          throwsA(isA<GarminAuthException>().having((e) => e.isRateLimit, 'rate limit', isTrue)));
      expect(calls, 1);
    });

    test('not signed in', () async {
      await expectLater(client(fakeGarmin(days), MemoryTokenStore()).fetchRange('2026-12-14', '2026-12-14'),
          throwsA(isA<GarminAuthException>()));
    });
  });

  test('redactSensitive strips tokens, e-mail and display name', () {
    final out = GarminConnectClient.redactSensitive(
        'Bearer abc.def user-x mail me@example.com {"refresh_token":"zzz"}',
        displayName: 'user-x');
    expect(out, isNot(contains('abc.def')));
    expect(out, isNot(contains('user-x')));
    expect(out, isNot(contains('me@example.com')));
    expect(out, isNot(contains('zzz')));
  });

  test('FileTokenStore writes the token file with mode 600', () {
    final dir = Directory.systemTemp.createTempSync('health_mcp_tok_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = FileTokenStore(File('${dir.path}/cfg/garmin_tokens.json'));
    store.write(_tokens);
    expect(store.read()!.diRefreshToken, 'refresh-1');
    if (!Platform.isWindows) {
      expect(modeOf(store.file.path), '600');
      expect(modeOf(store.file.parent.path), '700');
    }
    store.clear();
    expect(store.read(), isNull);
  });
}
