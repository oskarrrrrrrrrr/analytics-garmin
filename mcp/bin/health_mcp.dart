// health_mcp: local MCP server for Garmin health data.
//
//   health_mcp [serve]                 MCP over stdio (Claude Code / Claude Desktop)
//   health_mcp serve --http            MCP over Streamable HTTP (see docs/MCP-ORACLE.md)
//   health_mcp import-tokens FILE|-    store Garmin DI tokens (0600) after verifying them
//   health_mcp login                   sign in with e-mail + password (+ 2FA) instead
//   health_mcp import-gdpr ZIP         load a Garmin "Export your data" archive
//   health_mcp sync [--days N]         pull from Garmin Connect now
//   health_mcp status                  cache / login status
//   health_mcp call TOOL [JSON]        run one tool and print its JSON (debugging)
//   health_mcp http-token [--rotate]   create or print the HTTP bearer token
//
// In stdio mode stdout carries the protocol only; everything else goes to stderr.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dart_mcp/stdio.dart';
import 'package:health_mcp/health_mcp.dart';

Future<void> main(List<String> argv) async {
  final parser = ArgParser()
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addCommand(
        'serve',
        ArgParser()
          ..addFlag('http', negatable: false, help: 'Streamable HTTP instead of stdio')
          ..addOption('host', defaultsTo: '127.0.0.1')
          ..addOption('port', defaultsTo: '8765')
          ..addMultiOption('allow-origin', help: 'Browser Origin allowed to call /mcp')
          ..addMultiOption('allow-host', help: 'Host header name accepted on /mcp (default: any)')
          ..addFlag('no-auth', negatable: false, help: 'HTTP without bearer token (loopback only)'))
    ..addCommand('import-tokens', ArgParser()..addFlag('no-verify', negatable: false))
    ..addCommand('login')
    ..addCommand('import-gdpr', ArgParser()..addFlag('overwrite', negatable: false))
    ..addCommand('sync',
        ArgParser()
          ..addOption('days')
          ..addFlag('force', negatable: false, defaultsTo: true))
    ..addCommand('status')
    ..addCommand('call')
    ..addCommand('http-token', ArgParser()..addFlag('rotate', negatable: false));

  final ArgResults args;
  try {
    args = parser.parse(argv);
  } on FormatException catch (e) {
    stderr.writeln(e.message);
    stderr.writeln(_usage);
    exit(64);
  }
  if (args['help'] == true) {
    stdout.writeln(_usage);
    return;
  }

  final paths = HealthPaths.resolve();
  final cmd = args.command;
  final name = cmd?.name ?? 'serve';
  try {
    switch (name) {
      case 'serve':
        await _serve(paths, cmd);
      case 'import-tokens':
        await _importTokens(paths, cmd!);
      case 'login':
        await _login(paths);
      case 'import-gdpr':
        await _importGdpr(paths, cmd!);
      case 'sync':
        final days = cmd!['days'] == null ? null : int.tryParse(cmd['days'] as String);
        _print(await _service(paths).sync(days: days, force: cmd['force'] as bool));
      case 'status':
        _print(_service(paths).status());
      case 'call':
        await _call(paths, cmd!.rest);
      case 'http-token':
        _httpToken(paths, rotate: cmd!['rotate'] as bool);
    }
  } on HealthServiceException catch (e) {
    stderr.writeln('error: ${e.message}');
    exit(1);
  } on GarminAuthException catch (e) {
    stderr.writeln('Garmin: ${GarminConnectClient.redactSensitive(e.message)}');
    exit(1);
  }
}

const _usage = '''
health_mcp — MCP server for Garmin health data (openstrap_analytics)

  serve [--http --host H --port P --allow-host NAME]
                                     run the server (default: stdio)
  import-tokens FILE|-               store Garmin DI token JSON (verified first)
  login                              sign in with e-mail/password (+2FA)
  import-gdpr ZIP [--overwrite]      import a Garmin GDPR export
  sync [--days N]                    pull from Garmin Connect now
  status                             cache and login status
  call TOOL [JSON_ARGS]              run one tool, print its JSON
  http-token [--rotate]              create/print the HTTP bearer token

Files: tokens in ~/.config/health-mcp/ (0600), cache in ~/.local/share/health-mcp/.
Override with HEALTH_MCP_CONFIG_DIR / HEALTH_MCP_DATA_DIR.''';

GarminConnectClient? _client(HealthPaths paths) {
  final store = FileTokenStore(paths.tokensFile);
  return GarminConnectClient(store: store);
}

ProfileOverrides _overrides(HealthPaths paths) {
  final f = paths.profileFile;
  if (!f.existsSync()) return const ProfileOverrides();
  try {
    return ProfileOverrides(Map<String, Object?>.from(jsonDecode(f.readAsStringSync()) as Map));
  } catch (_) {
    stderr.writeln('warning: ${f.path} is not valid JSON; ignored');
    return const ProfileOverrides();
  }
}

HealthService _service(HealthPaths paths) {
  final minutes = int.tryParse(Platform.environment['HEALTH_MCP_AUTO_SYNC_MINUTES'] ?? '');
  return HealthService(
    store: HealthStore.at(paths),
    source: _client(paths),
    koerper: defaultKoerperCheckEngine(),
    overrides: _overrides(paths),
    autoSyncAfter: minutes == null
        ? const Duration(minutes: 60)
        : (minutes <= 0 ? null : Duration(minutes: minutes)),
  );
}

void _print(Object? json) => stdout.writeln(const JsonEncoder.withIndent('  ').convert(json));

Future<void> _serve(HealthPaths paths, ArgResults? cmd) async {
  final service = _service(paths);
  if (cmd == null || cmd['http'] != true) {
    final server = HealthMcpServer(stdioChannel(input: stdin, output: stdout), service);
    await server.done;
    exit(0);
  }
  final token = Platform.environment['HEALTH_MCP_HTTP_TOKEN'] ??
      (paths.httpTokenFile.existsSync() ? paths.httpTokenFile.readAsStringSync().trim() : null);
  final http = McpHttpServer(
    service,
    HttpTransportConfig(
      host: InternetAddress(cmd['host'] as String),
      port: int.parse(cmd['port'] as String),
      bearerToken: cmd['no-auth'] == true ? null : token,
      allowNoAuth: cmd['no-auth'] == true,
      allowedOrigins: (cmd['allow-origin'] as List<String>).toSet(),
      allowedHosts: (cmd['allow-host'] as List<String>).map((h) => h.toLowerCase()).toSet(),
    ),
    log: stderr.writeln,
  );
  await http.start();
  stderr.writeln('health-mcp listening on http://${cmd['host']}:${http.port}/mcp');
  final stop = Completer<void>();
  ProcessSignal.sigint.watch().listen((_) => stop.isCompleted ? null : stop.complete());
  if (!Platform.isWindows) {
    ProcessSignal.sigterm.watch().listen((_) => stop.isCompleted ? null : stop.complete());
  }
  await stop.future;
  await http.close();
  exit(0);
}

Future<void> _importTokens(HealthPaths paths, ArgResults cmd) async {
  if (cmd.rest.isEmpty) {
    stderr.writeln('usage: health_mcp import-tokens FILE   (or - for stdin)');
    exit(64);
  }
  final src = cmd.rest.first;
  final raw = src == '-' ? await stdin.transform(utf8.decoder).join() : File(src).readAsStringSync();
  if (cmd['no-verify'] == true) {
    final t = GarminTokens.tryParse(raw);
    if (t == null) throw const HealthServiceException('Not a Garmin token JSON.');
    FileTokenStore(paths.tokensFile).write(t);
    stderr.writeln('Stored (not verified) at ${paths.tokensFile.path}');
    return;
  }
  final client = _client(paths)!;
  final meta = await client.importTokenJson(raw);
  stderr.writeln('Garmin tokens verified and stored at ${paths.tokensFile.path} (0600)'
      '${meta.watchModel != null ? ' — ${meta.watchModel}' : ''}.');
  if (src != '-') {
    stderr.writeln('You can delete $src now; the server keeps its own copy.');
  }
  client.close();
}

String _prompt(String label, {bool secret = false}) {
  stderr.write(label);
  final term = stdin.hasTerminal;
  if (secret && term) stdin.echoMode = false;
  try {
    return stdin.readLineSync()?.trim() ?? '';
  } finally {
    if (secret && term) {
      stdin.echoMode = true;
      stderr.writeln();
    }
  }
}

Future<void> _login(HealthPaths paths) async {
  final client = _client(paths)!;
  final email = _prompt('Garmin e-mail: ');
  final password = _prompt('Password: ', secret: true);
  try {
    final meta = await client.signIn(email, password);
    stderr.writeln('Signed in${meta.watchModel != null ? ' (${meta.watchModel})' : ''}.');
  } on GarminMfaRequired {
    final code = _prompt('2FA code: ');
    final method = _prompt('Method [email/sms/totp] (email): ');
    final meta = await client.submitMfa(code, method: method.isEmpty ? 'email' : method);
    stderr.writeln('Signed in${meta.watchModel != null ? ' (${meta.watchModel})' : ''}.');
  }
  stderr.writeln('Tokens stored at ${paths.tokensFile.path} (0600).');
  client.close();
}

Future<void> _importGdpr(HealthPaths paths, ArgResults cmd) async {
  if (cmd.rest.isEmpty) {
    stderr.writeln('usage: health_mcp import-gdpr ZIP [--overwrite]');
    exit(64);
  }
  stderr.writeln('Importing and evaluating (a long history takes a minute)...');
  _print(await _service(paths).importGdpr(cmd.rest.first, overwrite: cmd['overwrite'] as bool));
}

Future<void> _call(HealthPaths paths, List<String> rest) async {
  if (rest.isEmpty) {
    stderr.writeln('usage: health_mcp call TOOL [JSON_ARGS]');
    exit(64);
  }
  final s = _service(paths);
  final a = rest.length > 1 ? jsonDecode(rest[1]) as Map<String, dynamic> : <String, dynamic>{};
  int d(int fallback) => (a['days'] as num?)?.toInt() ?? fallback;
  final out = switch (rest.first) {
    'get_today' => await s.getToday(),
    'get_day' => await s.getDay(a['date'] as String),
    'get_sleep' => await s.getSleep(d(7)),
    'get_workouts' => await s.getWorkouts(d(14)),
    'get_trend' => await s.getTrend(a['metric'] as String, d(30)),
    'get_koerper_check' => await s.getKoerperCheck(date: a['date'] as String?),
    'coach_context' => await s.coachContext(days: d(14), includeSeries: a['include_series'] == true),
    'sync_now' => await s.sync(days: a['days'] as int?, force: a['force'] == true),
    'get_status' => s.status(),
    _ => throw HealthServiceException('unknown tool ${rest.first}'),
  };
  _print(out);
}

void _httpToken(HealthPaths paths, {required bool rotate}) {
  final f = paths.httpTokenFile;
  if (!f.existsSync() || rotate) {
    writePrivateFile(f, generateBearerToken());
    stderr.writeln('New token written to ${f.path} (0600).');
  }
  stdout.writeln(f.readAsStringSync().trim());
}
