import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:health_mcp/health_mcp.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';
import 'support/synthetic_garmin.dart';

void main() {
  test('DayRecord JSON round trip keeps every field the server fills in', () {
    final day = syntheticDays(endDate: '2026-12-12', days: 1).single; // a Saturday run
    final rec = syntheticRecord(day, fetchedAtMs: 42);
    final back = DayRecord.fromJson(
        jsonDecode(jsonEncode(rec.toJson())) as Map<String, dynamic>);
    expect(jsonEncode(back.toJson()), jsonEncode(rec.toJson()));
    expect(back.input.workouts.single.hrSeries, isNotEmpty);
    expect(back.input.sleep!.stages, isNotEmpty);
    expect(back.extras['hrv_status'], 'BALANCED');
  });

  test('extractGarminExtras skips absent and non-finite values', () {
    final x = extractGarminExtras(
      summary: {'bodyBatteryMostRecentValue': null, 'maxStressLevel': 'n/a', 'totalKilocalories': 2100},
      hrv: {'hrvSummary': {'status': 'LOW'}},
    );
    expect(x, {'hrv_status': 'LOW', 'kcal_total': 2100.0});
  });

  test('HealthStore: dates, ranges, dirty marker, corrupt file tolerance', () {
    final dir = Directory.systemTemp.createTempSync('health_mcp_store_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = HealthStore(Directory('${dir.path}/data'));
    final recs = [for (final d in syntheticDays(endDate: '2026-12-14', days: 5)) syntheticRecord(d)];
    store.putDays(recs.sublist(2));
    expect(store.dirtyFrom, '2026-12-12');
    store.putDays(recs.sublist(0, 1));
    expect(store.dirtyFrom, '2026-12-10');
    expect(store.dates(), ['2026-12-10', '2026-12-12', '2026-12-13', '2026-12-14']);
    expect(store.range(from: '2026-12-11', to: '2026-12-13').map((r) => r.date),
        ['2026-12-12', '2026-12-13']);
    File('${dir.path}/data/days/2026-12-13.json').writeAsStringSync('{broken');
    expect(store.day('2026-12-13'), isNull);
    expect(store.range().length, 3);
    store.markClean();
    expect(store.dirtyFrom, isNull);
    if (!Platform.isWindows) expect(modeOf(store.root.path), '700');
  });

  test('isIsoDate', () {
    expect(isIsoDate('2026-12-14'), isTrue);
    expect(isIsoDate('2026-02-30'), isFalse);
    expect(isIsoDate('../etc/passwd'), isFalse);
  });

  group('GDPR ZIP import', () {
    List<int> zip() {
      final a = Archive();
      void add(String name, Object json) {
        final bytes = utf8.encode(jsonEncode(json));
        a.addFile(ArchiveFile(name, bytes.length, bytes));
      }

      add('DI_CONNECT/DI-Connect-Aggregator/UDSFile_2026-12-01_2026-12-31.json', [
        for (final d in ['2026-12-12', '2026-12-13'])
          {
            'calendarDate': d,
            'restingHeartRate': 51,
            'totalSteps': 8000,
            'averageStressLevel': 30,
            'bodyBatteryLowestValue': 20,
            'bodyBatteryHighestValue': 90,
          },
      ]);
      add('DI_CONNECT/DI-Connect-Wellness/2026-12-01_2026-12-31_sleepData.json', [
        {
          'calendarDate': '2026-12-13',
          'sleepStartTimestampGMT': '2026-12-12T23:00:00.0',
          'sleepEndTimestampGMT': '2026-12-13T06:30:00.0',
          'deepSleepSeconds': 5400,
          'lightSleepSeconds': 15000,
          'remSleepSeconds': 6000,
          'awakeSleepSeconds': 600,
        },
      ]);
      add('__MACOSX/._UDSFile_junk.json', [1]);
      add('DI_CONNECT/other/broken_hrv.json', 'not json'.codeUnits);
      add('README.txt', 'ignored');
      return ZipEncoder().encode(a);
    }

    test('parses UDS + sleep into DayRecords', () {
      final res = importGdprZipBytes(zip(), nowMs: 5);
      expect(res.days.map((d) => d.date), ['2026-12-12', '2026-12-13']);
      expect(res.days.first.source, 'gdpr_zip');
      expect(res.days.first.input.steps, 8000);
      expect(res.days.last.input.sleep?.effectiveSleepSec, 26400);
      expect(res.filesParsed, 3);
    });

    test('import keeps Connect days unless overwrite', () async {
      final f = makeFixture(days: 35);
      addTearDown(f.dispose);
      await f.service.sync(days: 35);
      final path = '${f.dir.path}/export.zip';
      File(path).writeAsBytesSync(zip());
      final r = await f.service.importGdpr(path);
      expect(r['days_written'], 0);
      expect(r['days_kept_from_cache'], 2);
      expect(f.store.day('2026-12-13')!.source, 'garmin_connect');
      final o = await f.service.importGdpr(path, overwrite: true);
      expect(o['days_written'], 2);
      expect(f.store.day('2026-12-13')!.source, 'gdpr_zip');
      expect(f.store.dirtyFrom, isNull);
    });

    test('import into an empty cache evaluates the days', () async {
      final f = makeFixture(days: 1);
      addTearDown(f.dispose);
      final path = '${f.dir.path}/export.zip';
      File(path).writeAsBytesSync(zip());
      final r = await f.service.importGdpr(path);
      expect(r['days_written'], 2);
      expect(f.store.evaluation('2026-12-13'), isNotNull);
      final day = await f.service.getDay('2026-12-13');
      expect((day['sleep'] as Map)['hours'], closeTo(7.33, 0.01));
    });
  });
}
