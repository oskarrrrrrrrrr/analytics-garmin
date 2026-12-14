import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:health_mcp/health_mcp.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';
import 'support/synthetic_garmin.dart';

void main() {
  group('private files', () {
    test('writePrivateFile leaves 0600 and refuses when the mode will not stick', () {
      if (Platform.isWindows) return;
      final dir = Directory.systemTemp.createTempSync('health_mcp_priv_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final ok = File('${dir.path}/cfg/secret');
      writePrivateFile(ok, 'token');
      expect(modeOf(ok.path), '600');
      expect(ok.readAsStringSync(), 'token');

      final bad = File('${dir.path}/cfg/other');
      expect(() => writePrivateFile(bad, 'token', setMode: (_, __) {}),
          throwsA(isA<FileSystemException>()));
      expect(bad.existsSync(), isFalse);
      expect(dir.listSync(recursive: true).whereType<File>().map((f) => f.path),
          [ok.path]); // no temp file left behind
    });
  });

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

    List<int> bigZip(int entries, int bytesEach) {
      final a = Archive();
      for (var i = 0; i < entries; i++) {
        // Compresses to almost nothing: the shape of a ZIP bomb.
        final body = utf8.encode('[{"calendarDate":"2026-12-12","pad":"${' ' * bytesEach}"}]');
        a.addFile(ArchiveFile('DI_CONNECT/UDSFile_$i.json', body.length, body));
      }
      return ZipEncoder().encode(a);
    }

    /// Rewrites every declared uncompressed size to [size], as a lying
    /// archive would (local headers and the central directory).
    List<int> lieAboutSizes(List<int> zip, int size) {
      final b = Uint8List.fromList(zip);
      final d = ByteData.sublistView(b);
      for (var i = 0; i + 4 <= b.length; i++) {
        final sig = d.getUint32(i, Endian.little);
        if (sig == 0x04034b50) d.setUint32(i + 22, size, Endian.little);
        if (sig == 0x02014b50) d.setUint32(i + 24, size, Endian.little);
      }
      return b;
    }

    test('an oversized entry is skipped, whatever size it declares', () {
      const limits = GdprLimits(maxEntryBytes: 1000);
      final honest = importGdprZipBytes(bigZip(1, 5000), limits: limits);
      expect(honest.filesParsed, 0);
      expect(honest.filesSkipped, 1);
      // An entry that inflates past its declared size is refused (archive
      // enforces the declared size, and the import counts real bytes on top).
      final lying = importGdprZipBytes(lieAboutSizes(bigZip(1, 5000), 10));
      expect(lying.filesParsed, 0);
      expect(lying.filesSkipped, 1);
      final ok = importGdprZipBytes(bigZip(1, 500), limits: limits);
      expect(ok.filesParsed, 1);
    });

    test('total decompressed bytes and entry count are capped', () {
      expect(
          () => importGdprZipBytes(bigZip(5, 3000),
              limits: const GdprLimits(maxEntryBytes: 10000, maxTotalBytes: 10000)),
          throwsA(isA<GdprImportLimitException>()));
      expect(() => importGdprZipBytes(bigZip(6, 10), limits: const GdprLimits(maxEntries: 5)),
          throwsA(isA<GdprImportLimitException>()));
      expect(importGdprZipBytes(bigZip(5, 10), limits: const GdprLimits(maxEntries: 5)).filesParsed, 5);
    });

    test('GDPR activity names are parsed by analytics but never cached or shown', () async {
      final a = Archive();
      void add(String name, Object json) {
        final bytes = utf8.encode(jsonEncode(json));
        a.addFile(ArchiveFile(name, bytes.length, bytes));
      }

      add('DI_CONNECT/DI-Connect-Fitness/user_0_summarizedActivities.json', [
        {
          'summarizedActivitiesExport': [
            {
              'activityId': 77,
              'name': 'Sampletown Running',
              'activityType': 'running',
              'startTimeGmt': DateTime.utc(2026, 12, 12, 17).millisecondsSinceEpoch.toDouble(),
              'duration': 2700000.0,
              'distance': 810000.0,
              'avgHr': 148.0,
            },
          ],
        },
      ]);
      final bytes = ZipEncoder().encode(a);
      final res = importGdprZipBytes(bytes);
      final w = res.days.expand((d) => d.input.workouts).single;
      expect(w.activityName, 'Sampletown Running'); // analytics does parse it
      expect(jsonEncode(res.days.map((d) => d.toJson()).toList()), isNot(contains('Sampletown')));

      final f = makeFixture(days: 1);
      addTearDown(f.dispose);
      final path = '${f.dir.path}/export.zip';
      File(path).writeAsBytesSync(bytes);
      await f.service.importGdpr(path);
      final out = jsonEncode([
        await f.service.getWorkouts(30),
        await f.service.getDay('2026-12-12'),
        await f.service.coachContext(days: 30, includeSeries: true),
      ]);
      expect(out, contains('running'));
      expect(out, isNot(contains('Sampletown')));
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
