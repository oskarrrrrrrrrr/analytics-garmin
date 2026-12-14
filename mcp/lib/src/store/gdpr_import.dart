// Garmin "Export your data" (GDPR) ZIP -> DayRecords, through the same
// `parseGarminGdprExport` the iOS app uses. The file classification mirrors
// the app's `importGdprZip`: UDS daily summaries, sleep, HRV and summarized
// activities; every other file in the export is ignored.

import 'dart:convert';
import 'dart:typed_data';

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

/// Limits against ZIP bombs and absurd archives. They are checked on the
/// bytes actually decompressed, not on the sizes the archive declares.
class GdprLimits {
  /// Largest single JSON file read (a full Garmin export's largest is a few MB).
  final int maxEntryBytes;

  /// Most bytes decompressed in total over all files that are read.
  final int maxTotalBytes;

  /// Most entries the archive may list.
  final int maxEntries;

  const GdprLimits({
    this.maxEntryBytes = 128 * 1024 * 1024,
    this.maxTotalBytes = 512 * 1024 * 1024,
    this.maxEntries = 50000,
  });
}

/// The archive breaks a [GdprLimits] limit; nothing was imported.
class GdprImportLimitException implements Exception {
  final String message;
  const GdprImportLimitException(this.message);
  @override
  String toString() => message;
}

GdprImportResult importGdprZip(String zipPath,
    {bool strictNocturnalOnly = true, int? nowMs, GdprLimits limits = const GdprLimits()}) {
  final input = InputFileStream(zipPath);
  try {
    return _decode(ZipDecoder().decodeStream(input),
        strictNocturnalOnly: strictNocturnalOnly, nowMs: nowMs, limits: limits);
  } finally {
    input.closeSync();
  }
}

/// Same as [importGdprZip] for an in-memory archive (tests).
GdprImportResult importGdprZipBytes(List<int> bytes,
        {bool strictNocturnalOnly = true, int? nowMs, GdprLimits limits = const GdprLimits()}) =>
    _decode(ZipDecoder().decodeBytes(bytes),
        strictNocturnalOnly: strictNocturnalOnly, nowMs: nowMs, limits: limits);

/// Collects decompressed bytes and throws once more than [cap] arrive.
/// archive 4.7 already refuses entries that inflate past their declared size;
/// this counts real bytes regardless, so the total cap does not depend on it.
class _CappedOutput extends OutputMemoryStream {
  final int cap;
  _CappedOutput(this.cap) : super(size: 64 * 1024);

  void _check(int n) {
    if (length + n > cap) throw const _EntryTooLarge();
  }

  @override
  void writeByte(int value) {
    _check(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _check(length ?? bytes.length);
    super.writeBytes(bytes, length: length);
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    _check(end - start);
    super.writeRange(bytes, start, end);
  }

  @override
  void writeStream(InputStream stream) {
    _check(stream.length);
    super.writeStream(stream);
  }

  // A declared size is not trusted for preallocation beyond the cap.
  @override
  void reserve(int total) {
    if (total <= cap) super.reserve(total);
  }
}

class _EntryTooLarge implements Exception {
  const _EntryTooLarge();
}

GdprImportResult _decode(Archive archive,
    {required bool strictNocturnalOnly, int? nowMs, required GdprLimits limits}) {
  if (archive.length > limits.maxEntries) {
    throw GdprImportLimitException(
        'The archive lists ${archive.length} entries (limit ${limits.maxEntries}); '
        'this does not look like a Garmin export. Nothing was imported.');
  }
  var totalBytes = 0;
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
    if (entry.size > limits.maxEntryBytes) {
      skipped++;
      if (skippedNames.length < 10) skippedNames.add(base);
      continue;
    }
    final remaining = limits.maxTotalBytes - totalBytes;
    final out = _CappedOutput(
        remaining < limits.maxEntryBytes ? remaining : limits.maxEntryBytes);
    try {
      entry.writeContent(out);
    } on _EntryTooLarge {
      if (out.cap < limits.maxEntryBytes) {
        throw GdprImportLimitException(
            'The archive decompresses to more than ${limits.maxTotalBytes} bytes '
            'of health files; nothing was imported.');
      }
      skipped++;
      if (skippedNames.length < 10) skippedNames.add(base);
      continue;
    } catch (_) {
      skipped++;
      if (skippedNames.length < 10) skippedNames.add(base);
      continue;
    }
    totalBytes += out.length;
    try {
      final decoded = jsonDecode(utf8.decode(out.getBytes()));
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
