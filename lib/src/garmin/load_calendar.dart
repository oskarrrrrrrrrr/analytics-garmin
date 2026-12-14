/// Civil labels have exactly one day between neighbours even during DST.
DateTime? calendarDay(String? date) {
  if (date == null || date.length != 10) return null;
  final day = DateTime.tryParse('${date}T00:00:00Z');
  return day != null && day.toIso8601String().startsWith(date) ? day : null;
}

/// Advance the load clock even when an observed day has no usable HR.
/// This is a decay assumption for the model, not an observed zero TRIMP.
void appendCalendarLoad(List<double> history, DateTime? previous,
    DateTime? current, double? trimp) {
  final measured = trimp != null && trimp.isFinite && trimp >= 0;
  if (previous != null && current != null) {
    final days = current.difference(previous).inDays;
    // Bound malformed multi-century input. After 5 years even 42-day CTL
    // has less than 2e-19 of the original load remaining.
    final missing = (days - (measured ? 1 : 0)).clamp(0, 1826);
    history.addAll(List<double>.filled(missing, 0));
  }
  if (measured) history.add(trimp);
}
