// Garmin "Export your data" (GDPR) ZIP -> DayRecords, through the same
// `parseGarminGdprExport` the iOS app uses. The file classification mirrors
// the app's `importGdprZip`: UDS daily summaries, sleep, HRV and summarized
// activities; every other file in the export is ignored.

import 'dart:convert';

import 'package:archive/archive_io.dart';
import 'package:openstrap_analytics/garmin.dart';

import 'day_record.dart';

class GdprImportResult {
  final List<DayRecord> days;
  final int filesParsed;
  final int filesSkipped;
  final List<String> skippedNames;
  const GdprImportResult(
      this.days, this.filesParsed, this.filesSkipped, this.skippedNames);
}

const _maxEntryBytes = 128 * 1024 * 1024;

GdprImportResult importGdprZip(String zipPath,
    {bool strictNocturnalOnly = true, int? nowMs}) {
  final input = InputFileStream(zipPath);
  try {
    return _decode(ZipDecoder().decodeStream(input),
        strictNocturnalOnly: strictNocturnalOnly, nowMs: nowMs);
  } finally {
    input.closeSync();
  }
}

/// Same as [importGdprZip] for an in-memory archive (tests).
GdprImportResult importGdprZipBytes(List<int> bytes,
        {bool strictNocturnalOnly = true, int? nowMs}) =>
    _decode(ZipDecoder().decodeBytes(bytes),
        strictNocturnalOnly: strictNocturnalOnly, nowMs: nowMs);

GdprImportResult _decode(Archive archive,
    {required bool strictNocturnalOnly, int? nowMs}) {
  final uds = <Map<String, dynamic>>[];
  final sleep = <Map<String, dynamic>>[];
  final hrv = <Map<String, dynamic>>[];
  final acts = <Map<String, dynamic>>[];
  var parsed = 0;
  var skipped = 0;
  final skippedNames = <String>[];

  for (final entry in archive) {
    if (!entry.isFile) continue;
    final normalized = entry.name.replaceAll('\\', '/').toLowerCase();
    if (!normalized.endsWith('.json')) continue;
    final base = normalized.split('/').last;
    if (base.startsWith('._')) continue; // macOS AppleDouble metadata
    final List<Map<String, dynamic>>? target;
    if (base.startsWith('udsfile') || base.startsWith('uds_file')) {
      target = uds;
    } else if (base.contains('sleepdata') || base.contains('sleep_data')) {
      target = sleep;
    } else if (base.contains('hrv')) {
      target = hrv;
    } else if (base.contains('summarizedactivities') ||
        base.contains('summarized_activities')) {
      target = acts;
    } else {
      target = null;
    }
    if (target == null) continue;
    if (entry.size > _maxEntryBytes) {
      skipped++;
      if (skippedNames.length < 10) skippedNames.add(base);
      continue;
    }
    try {
      final decoded = jsonDecode(utf8.decode(entry.content));
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map<String, dynamic>) target.add(item);
        }
        parsed++;
      } else if (decoded is Map<String, dynamic>) {
        target.add(decoded);
        parsed++;
      } else {
        skipped++;
        if (skippedNames.length < 10) skippedNames.add(base);
      }
    } catch (_) {
      skipped++;
      if (skippedNames.length < 10) skippedNames.add(base);
    }
  }

  final days = parseGarminGdprExport(
    udsRecords: uds,
    sleepRecords: sleep,
    hrvRecords: hrv,
    activityRecords: acts,
    strictNocturnalOnly: strictNocturnalOnly,
  );
  final at = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  return GdprImportResult(
    [
      for (final d in days)
        DayRecord(input: d, source: 'gdpr_zip', fetchedAtMs: at),
    ],
    parsed,
    skipped,
    skippedNames,
  );
}
