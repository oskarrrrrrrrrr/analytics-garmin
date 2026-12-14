// Garmin DI OAuth2 tokens and where they live.
//
// Same JSON shape the iOS app imports (`{di_token, di_refresh_token,
// di_client_id}`), plus optional `display_name` / `expires_at_sec` that the
// client fills in itself. On disk: ~/.config/health-mcp/garmin_tokens.json,
// mode 0600, written atomically on every refresh.

import 'dart:convert';
import 'dart:io';

import '../paths.dart';

class GarminTokens {
  final String diToken;
  final String diRefreshToken;
  final String diClientId;
  final String? displayName;

  /// Epoch-seconds expiry of [diToken], for proactive refresh.
  final int? expiresAtSec;

  const GarminTokens({
    required this.diToken,
    required this.diRefreshToken,
    required this.diClientId,
    this.displayName,
    this.expiresAtSec,
  });

  bool isExpiringSoon(DateTime now) {
    final exp = expiresAtSec;
    if (exp == null) return false;
    return now.millisecondsSinceEpoch ~/ 1000 >= exp - 120;
  }

  GarminTokens copyWith({
    String? diToken,
    String? diRefreshToken,
    String? displayName,
    int? expiresAtSec,
  }) =>
      GarminTokens(
        diToken: diToken ?? this.diToken,
        diRefreshToken: diRefreshToken ?? this.diRefreshToken,
        diClientId: diClientId,
        displayName: displayName ?? this.displayName,
        expiresAtSec: expiresAtSec ?? this.expiresAtSec,
      );

  Map<String, dynamic> toJson() => {
        'di_token': diToken,
        'di_refresh_token': diRefreshToken,
        'di_client_id': diClientId,
        if (displayName != null) 'display_name': displayName,
        if (expiresAtSec != null) 'expires_at_sec': expiresAtSec,
      };

  /// Parse the token JSON, or null when a required field is missing.
  static GarminTokens? tryParse(String raw) {
    try {
      final j = jsonDecode(raw.trim());
      if (j is! Map<String, dynamic>) return null;
      final t = j['di_token'];
      final r = j['di_refresh_token'];
      final c = j['di_client_id'];
      if (t is! String || t.isEmpty) return null;
      if (r is! String || r.isEmpty) return null;
      if (c is! String || c.isEmpty) return null;
      return GarminTokens(
        diToken: t,
        diRefreshToken: r,
        diClientId: c,
        displayName: j['display_name'] as String?,
        expiresAtSec: (j['expires_at_sec'] as num?)?.toInt(),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Persistence for [GarminTokens]. The client calls [write] after every
/// refresh because Garmin may rotate the refresh token.
abstract class GarminTokenStore {
  GarminTokens? read();
  void write(GarminTokens tokens);
  void clear();
}

class MemoryTokenStore implements GarminTokenStore {
  GarminTokens? _tokens;
  int writes = 0;
  MemoryTokenStore([this._tokens]);

  @override
  GarminTokens? read() => _tokens;

  @override
  void write(GarminTokens tokens) {
    writes++;
    _tokens = tokens;
  }

  @override
  void clear() => _tokens = null;
}

/// Tokens in a 0600 file. Never logs the contents.
class FileTokenStore implements GarminTokenStore {
  final File file;
  FileTokenStore(this.file);

  @override
  GarminTokens? read() {
    if (!file.existsSync()) return null;
    return GarminTokens.tryParse(file.readAsStringSync());
  }

  @override
  void write(GarminTokens tokens) =>
      writePrivateFile(file, jsonEncode(tokens.toJson()));

  @override
  void clear() {
    if (file.existsSync()) file.deleteSync();
  }
}
