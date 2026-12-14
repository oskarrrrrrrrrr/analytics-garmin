import 'package:health_mcp/health_mcp.dart';
import 'package:health_mcp/src/service/koerper_engine_garmin.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

void main() {
  test('the default engine is the analytics Körper-Check', () {
    expect(defaultKoerperCheckEngine(), isA<GarminKoerperCheckEngine>());
  });

  test('healthy history is green, an illness drift turns it red', () async {
    final healthy = makeFixture(days: 40, koerper: const GarminKoerperCheckEngine());
    addTearDown(healthy.dispose);
    await healthy.service.sync(days: 40);
    final ok = await healthy.service.getKoerperCheck();
    expect(ok['available'], isTrue);
    expect(ok['light'], 'green');

    final sick = makeFixture(
        days: 40, sickFrom: '2026-12-12', koerper: const GarminKoerperCheckEngine());
    addTearDown(sick.dispose);
    await sick.service.sync(days: 40);
    final k = await sick.service.getKoerperCheck();
    expect(k['light'], 'red');
    expect(k['reasons'], isNotEmpty);
    final today = await sick.service.getToday();
    expect(today['koerper_check'], 'red');
  });
}
