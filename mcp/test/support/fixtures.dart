import 'dart:io';

import 'package:health_mcp/health_mcp.dart';

import 'synthetic_garmin.dart';

/// 09:00 local on the synthetic "today".
DateTime fixedNow() => DateTime(2026, 12, 14, 9);

class Fixture {
  final Directory dir;
  final HealthStore store;
  final FakeGarminSource source;
  final HealthService service;
  Fixture(this.dir, this.store, this.source, this.service);

  void dispose() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}

/// A temp cache plus a fake Garmin that knows [days] synthetic days ending
/// today. Nothing is synced until the test asks for it.
Fixture makeFixture({
  int days = 40,
  String? sickFrom,
  KoerperCheckEngine? koerper,
  Duration? autoSyncAfter,
  DateTime Function()? clock,
}) {
  final dir = Directory.systemTemp.createTempSync('health_mcp_test_');
  final store = HealthStore(Directory('${dir.path}/data'));
  final source = FakeGarminSource(
      syntheticDays(endDate: '2026-12-14', days: days, sickFrom: sickFrom));
  final service = HealthService(
    store: store,
    source: source,
    koerper: koerper,
    clock: clock ?? fixedNow,
    autoSyncAfter: autoSyncAfter,
    useIsolate: false,
  );
  return Fixture(dir, store, source, service);
}
