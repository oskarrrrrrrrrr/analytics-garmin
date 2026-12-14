// Where the server keeps its secrets and its data.
//
//   config (tokens, bearer secret)  ~/.config/health-mcp/        (0700 dir, 0600 files)
//   data   (day cache, sync state)  ~/.local/share/health-mcp/   (0700 dir)
//
// Both follow the XDG base-directory variables when set, and can be pinned
// with HEALTH_MCP_CONFIG_DIR / HEALTH_MCP_DATA_DIR (tests, containers).

import 'dart:convert';
import 'dart:io';

class HealthPaths {
  final Directory configDir;
  final Directory dataDir;

  const HealthPaths({required this.configDir, required this.dataDir});

  /// Resolve the default locations from [env] (defaults to the process
  /// environment).
  factory HealthPaths.resolve([Map<String, String>? env]) {
    final e = env ?? Platform.environment;
    final home = e['HOME'] ?? e['USERPROFILE'] ?? '.';
    final config = e['HEALTH_MCP_CONFIG_DIR'] ??
        '${e['XDG_CONFIG_HOME'] ?? '$home/.config'}/health-mcp';
    final data = e['HEALTH_MCP_DATA_DIR'] ??
        '${e['XDG_DATA_HOME'] ?? '$home/.local/share'}/health-mcp';
    return HealthPaths(configDir: Directory(config), dataDir: Directory(data));
  }

  File get tokensFile => File('${configDir.path}/garmin_tokens.json');
  File get httpTokenFile => File('${configDir.path}/http_bearer_token');
  File get profileFile => File('${configDir.path}/profile.json');
  Directory get daysDir => Directory('${dataDir.path}/days');
  File get stateFile => File('${dataDir.path}/state.json');
}

/// Create [dir] (and parents) and restrict it to the current user.
void ensurePrivateDir(Directory dir) {
  if (!dir.existsSync()) dir.createSync(recursive: true);
  chmod('700', dir.path);
}

/// Write [contents] to [file] atomically (temp file + rename) and leave it
/// readable by the owner only. The temp file is chmod'ed before any secret is
/// written into it, so there is no window where the secret is world-readable.
///
/// Throws a [FileSystemException] (and writes nothing) when the mode cannot be
/// set to 0600, rather than leaving a secret readable by others. [setMode] is
/// for tests.
void writePrivateFile(File file, String contents,
    {void Function(String mode, String path) setMode = chmod}) {
  ensurePrivateDir(file.parent);
  final tmp = File('${file.path}.tmp-$pid');
  tmp.writeAsStringSync('');
  setMode('600', tmp.path);
  if (!Platform.isWindows && modeOf(tmp.path) != '600') {
    final mode = modeOf(tmp.path);
    tmp.deleteSync();
    throw FileSystemException(
        'Could not restrict the file to its owner (mode $mode, need 600); '
        'nothing was written', file.path);
  }
  tmp.writeAsStringSync(contents, flush: true);
  tmp.renameSync(file.path);
}

/// Write [json] atomically (not secret: default permissions inside a 0700 dir).
void writeJsonFile(File file, Object? json) {
  if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
  final tmp = File('${file.path}.tmp-$pid');
  tmp.writeAsStringSync(jsonEncode(json), flush: true);
  tmp.renameSync(file.path);
}

/// Best-effort chmod. Windows has no POSIX modes; there the directory ACL of
/// the user profile is what protects the files.
void chmod(String mode, String path) {
  if (Platform.isWindows) return;
  try {
    Process.runSync('chmod', [mode, path]);
  } catch (_) {}
}

/// The POSIX mode bits of [path] as an octal string (e.g. `600`), or null.
String? modeOf(String path) {
  final stat = FileStat.statSync(path);
  if (stat.type == FileSystemEntityType.notFound) return null;
  return (stat.mode & 0x1ff).toRadixString(8);
}
