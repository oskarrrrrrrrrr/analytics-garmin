// Körper-Check validation harness (research use only).
//
//   dart run tool/illness_validation/illness_validation.dart extract \
//       --raw ~/data/illness-validation/stanford/COVID-19-Wearables \
//       --out ~/data/illness-validation/derived/nights.csv
//
//   dart run tool/illness_validation/illness_validation.dart run \
//       --nights ~/data/illness-validation/derived/nights.csv \
//       --labels ~/data/illness-validation/labels/labels.csv [--sweep]
//
//   dart run tool/illness_validation/illness_validation.dart synthetic [--sweep]
//
// Prints aggregated metrics only (no per-participant rows). Keep every input
// and derived file under ~/data/illness-validation/, never in the repository.

import 'dart:io';

import 'src/metrics.dart';
import 'src/model.dart';
import 'src/reference_detector.dart';
import 'src/stanford.dart';
import 'src/synthetic.dart';

void main(List<String> args) {
  if (args.isEmpty) {
    _usage();
    exit(2);
  }
  final opts = <String, String>{};
  for (var i = 1; i < args.length; i++) {
    final a = args[i];
    if (!a.startsWith('--')) continue;
    final key = a.substring(2);
    if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
      opts[key] = args[++i];
    } else {
      opts[key] = 'true';
    }
  }
  switch (args.first) {
    case 'extract':
      _extract(opts);
    case 'run':
      final nights = readNights(File(_req(opts, 'nights')));
      final labels = readLabels(File(_req(opts, 'labels')));
      _report(buildParticipants(nights, labels), opts);
    case 'synthetic':
      _report(syntheticCohort(seed: int.tryParse(opts['seed'] ?? '') ?? 7), opts);
    default:
      _usage();
      exit(2);
  }
}

String _req(Map<String, String> opts, String key) {
  final v = opts[key];
  if (v == null) {
    stderr.writeln('missing --$key');
    exit(2);
  }
  return v;
}

void _usage() => stderr.writeln(
    'usage: illness_validation.dart extract --raw DIR --out NIGHTS.csv\n'
    '       illness_validation.dart run --nights NIGHTS.csv --labels LABELS.csv [--sweep]\n'
    '       illness_validation.dart synthetic [--seed N] [--sweep]');

void _extract(Map<String, String> opts) {
  final dir = Directory(_req(opts, 'raw'));
  final groups = groupFiles(dir);
  final ids = groups.keys.toList()..sort();
  final rows = <NightRow>[];
  var i = 0;
  for (final id in ids) {
    rows.addAll(extractParticipant(id, groups[id]!));
    i++;
    if (i % 10 == 0) stderr.writeln('  $i/${ids.length} participants');
  }
  final out = File(_req(opts, 'out'))..parent.createSync(recursive: true);
  writeNights(out, rows);
  final sleep = rows.where((r) => r.source == 'sleep').length;
  stdout.writeln('participants: ${ids.length}, nights: ${rows.length} '
      '(sleep window: $sleep, low-step fallback: ${rows.length - sleep})');
}

void _report(List<Participant> ps, Map<String, String> opts) {
  final withNights = ps.where((p) => p.nights.isNotEmpty).toList();
  final positives = withNights.where((p) => p.onsets.isNotEmpty).length;
  final healthy = withNights.where((p) => p.healthy).length;
  final undated = withNights.length - positives - healthy;
  final nights = withNights.fold<int>(0, (a, p) => a + p.nights.length);
  stdout.writeln('participants with nights: ${withNights.length} '
      '(positives with onset date: $positives, healthy: $healthy, '
      'labelled-ill without date: $undated), nights: $nights, '
      'onsets: ${withNights.fold<int>(0, (a, p) => a + p.onsets.length)}');

  const def = ReferenceParams();
  for (final level in [AlertLevel.yellow, AlertLevel.red]) {
    final r = evaluate(withNights, ReferenceHrDetector(def), alertAt: level);
    stdout.writeln('\n## default ${def.label}, alert at ${level.name}');
    _printResult(r);
  }

  final perms = int.tryParse(opts['permutations'] ?? '') ?? 1000;
  stdout.writeln('\n## chance baseline ($perms random 11-day windows per '
      'episode, same participant, outside illness windows, seed 42)');
  stdout.writeln('| detector | alert | lead metric | episodes | observed hit '
      'rate | chance | lift [95 % CI] | p (perm.) | median lead | lead ≥1 d |');
  stdout.writeln('|---|---|---|---|---|---|---|---|---|---|');
  for (final (label, params) in [
    ('default', def),
    ('recommended', recommendedParams),
  ]) {
    for (final level in [AlertLevel.yellow, AlertLevel.red]) {
      for (final fresh in [false, true]) {
        final c = chanceBaseline(withNights, ReferenceHrDetector(params),
            alertAt: level, fresh: fresh, permutations: perms);
        stdout.writeln('| $label ${params.label} | ${level.name} '
            '| ${fresh ? 'fresh run' : 'any alert'} | ${c.episodes} '
            '| ${pct(c.observed)} | ${pct(c.chance)} '
            '| ${fmt(c.lift * 100, 0)} pp [${fmt(c.ciLow * 100, 0)}, '
            '${fmt(c.ciHigh * 100, 0)}] | ${fmt(c.pValue, 3)} '
            '| ${fmt(c.medianLead, 1)} | ${pct(c.shareLeadAtLeast(1))} |');
      }
    }
  }

  if (opts['sweep'] == 'true') {
    stdout.writeln('\n## sweep (reference RHR detector)');
    stdout.writeln('| alert | zYellow | k | h | evaluable | hit rate | '
        'median lead | lead ≥1 d | FA/month healthy | FA/month positives | '
        'FA/month pooled |');
    stdout.writeln('|---|---|---|---|---|---|---|---|---|---|---|');
    for (final level in [AlertLevel.yellow, AlertLevel.red]) {
      for (final z in [1.5, 2.0, 2.5, 3.0]) {
        for (final k in [0.25, 0.5, 1.0]) {
          for (final h in [3.0, 5.0, 8.0]) {
            final p = ReferenceParams(zYellow: z, cusumK: k, cusumH: h);
            final r =
                evaluate(withNights, ReferenceHrDetector(p), alertAt: level);
            stdout.writeln('| ${level.name} | $z | $k | ${h.toStringAsFixed(0)} '
                '| ${r.evaluableOnsets} | ${pct(r.hitRate)} '
                '| ${fmt(r.medianLead, 1)} | ${pct(r.shareLeadAtLeast(1))} '
                '| ${fmt(r.healthyFaPerMonth)} | ${fmt(r.positiveFaPerMonth)} '
                '| ${fmt(r.pooledFaPerMonth)} |');
          }
        }
      }
    }
  }
}

void _printResult(EvalResult r) {
  stdout.writeln('onsets: ${r.onsets}, evaluable (baseline ready in '
      '[-7,+3]): ${r.evaluableOnsets}, hits: ${r.hits} '
      '(hit rate ${pct(r.hitRate)})');
  stdout.writeln('lead time days: median ${fmt(r.medianLead, 1)}, '
      '≥1 day before onset: ${pct(r.shareLeadAtLeast(1))} of evaluable onsets');
  stdout.writeln('lead histogram (days before onset → hits): '
      '${r.leadHistogram.entries.map((e) => '${e.key}:${e.value}').join(' ')}');
  stdout.writeln('false alarms/person-month: healthy ${fmt(r.healthyFaPerMonth)} '
      '(${r.healthyFalseAlarms} over ${fmt(r.healthyNights / daysPerMonth, 1)} '
      'person-months), positives outside illness windows '
      '${fmt(r.positiveFaPerMonth)} (${r.positiveFalseAlarms} over '
      '${fmt(r.positiveNights / daysPerMonth, 1)} person-months), pooled '
      '${fmt(r.pooledFaPerMonth)}');
}
