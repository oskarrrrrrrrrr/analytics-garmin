import 'package:openstrap_analytics/garmin.dart';
import 'package:test/test.dart';

GarminDayInput _day(Object? sleepNeed) => GarminDayInput.fromGarminConnectJson(
      date: '2026-12-14',
      sleep: {
        'dailySleepDTO': {
          'calendarDate': '2026-12-14',
          'sleepTimeSeconds': 21360,
          if (sleepNeed != null) 'sleepNeed': sleepNeed,
        },
      },
    );

void main() {
  test("Garmin's own sleep need is read from dailySleepDTO.sleepNeed.actual", () {
    expect(_day({'baseline': 480, 'actual': 510}).garminSleepNeedMin, 510.0);
    expect(_day(null).garminSleepNeedMin, isNull);
  });

  test('placeholder sleep needs outside 4 h…14 h are dropped', () {
    expect(_day({'actual': 0}).garminSleepNeedMin, isNull);
    expect(_day({'actual': 900}).garminSleepNeedMin, isNull);
    expect(_day({'actual': 'n/a'}).garminSleepNeedMin, isNull);
  });

}
