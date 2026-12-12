import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest_10y.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import 'package:conversationfit/features/reminders/reminder_notifier.dart';

void main() {
  group('fixedOffsetZone fallback', () {
    test('keeps the wall-clock time at the device offset', () {
      final zone = fixedOffsetZone(const Duration(hours: 2));
      expect(zone.name, 'GMT+02:00');
      final at = tz.TZDateTime(zone, 2026, 1, 15, 9);
      expect(at.toUtc(), DateTime.utc(2026, 1, 15, 7));
    });

    test('names negative and half-hour offsets', () {
      expect(fixedOffsetZone(const Duration(hours: -3, minutes: -30)).name,
          'GMT-03:30');
      expect(fixedOffsetZone(Duration.zero).name, 'GMT+00:00');
    });
  });
  // Tomorrow by the calendar, not 24 hours on.
  group('nextDailyAt', () {
    setUpAll(tzdata.initializeTimeZones);

    test('keeps the time of day across a daylight saving change', () {
      final berlin = tz.getLocation('Europe/Berlin');
      // The clocks go forward in the night after this.
      final now = tz.TZDateTime(berlin, 2026, 3, 28, 10);
      final at = nextDailyAt(now, 9, 0);
      expect((at.year, at.month, at.day, at.hour, at.minute),
          (2026, 3, 29, 9, 0));
      expect(at.toUtc(), DateTime.utc(2026, 3, 29, 7));
    });

    test('today while the time is still ahead', () {
      final berlin = tz.getLocation('Europe/Berlin');
      final at = nextDailyAt(tz.TZDateTime(berlin, 2026, 3, 28, 8), 9, 30);
      expect((at.day, at.hour, at.minute), (28, 9, 30));
    });
  });
}
