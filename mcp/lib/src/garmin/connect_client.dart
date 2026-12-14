// Pure-Dart Garmin Connect client (DI OAuth2 bearer + refresh), headless.
//
// Ported from the iOS app's `lib/integrations/garmin_connect.dart` with the
// Flutter parts removed (ChangeNotifier, FlutterSecureStorage,
// SharedPreferences). Same endpoints, same headers, same error policy:
//   * auth (401/403), rate limit (429) and offline errors abort the sync, so
//     an outage never overwrites cached days with empty ones;
//   * one failing optional stream (HRV, respiration, ...) is recorded as a
//     partial error and the rest of the day still syncs;
//   * error text never contains tokens, cookies, e-mail or display name.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate, SocketException;

import 'package:http/http.dart' as http;
import 'package:openstrap_analytics/garmin.dart';

import '../store/day_record.dart';
import 'tokens.dart';

class GarminAuthException implements Exception {
  final String message;
  final int? statusCode;
  final bool isRateLimit;
  final bool isServerError;
  final bool isOffline;
  final bool isTimeout;
  final bool isInvalidCredentials;
  const GarminAuthException(
    this.message, {
    this.statusCode,
    this.isRateLimit = false,
    this.isServerError = false,
    this.isOffline = false,
    this.isTimeout = false,
    this.isInvalidCredentials = false,
  });

  @override
  String toString() => message;
}

class GarminMfaRequired implements Exception {
  const GarminMfaRequired();
  @override
  String toString() => 'Garmin asks for a 2FA code.';
}

class GarminUserMeta {
  final String? displayName;
  final String? gender;
  final double? weightKg;
  final double? heightCm;
  final int? ageYears;
  final String? watchModel;

  const GarminUserMeta({
    this.displayName,
    this.gender,
    this.weightKg,
    this.heightCm,
    this.ageYears,
    this.watchModel,
  });
}

/// Anonymous summary of one sync: counts and error codes only.
class GarminSyncDiagnostics {
  final int syncedAtMs;
  final int daysRequested;
  final int daysReceived;
  final String fromDate;
  final String toDate;
  final int sleepDays;
  final int hrvDays;
  final int hrDays;
  final int workoutsFetched;
  final List<String> partialErrors;

  const GarminSyncDiagnostics({
    required this.syncedAtMs,
    required this.daysRequested,
    required this.daysReceived,
    required this.fromDate,
    required this.toDate,
    required this.sleepDays,
    required this.hrvDays,
    required this.hrDays,
    required this.workoutsFetched,
    this.partialErrors = const [],
  });

  Map<String, Object?> toJson() => {
        'synced_at_ms': syncedAtMs,
        'days_requested': daysRequested,
        'days_received': daysReceived,
        'from': fromDate,
        'to': toDate,
        'sleep_days': sleepDays,
        'hrv_days': hrvDays,
        'hr_days': hrDays,
        'workouts_fetched': workoutsFetched,
        // Missing streams on single days are normal; keep the list short.
        'partial_errors': partialErrors.take(20).toList(),
        if (partialErrors.length > 20)
          'partial_errors_more': partialErrors.length - 20,
      };
}

class GarminFetchResult {
  final List<DayRecord> days;
  final GarminUserMeta meta;
  final GarminSyncDiagnostics diagnostics;
  const GarminFetchResult(this.days, this.meta, this.diagnostics);
}

/// What the sync service needs from Garmin. The real client implements it;
/// tests pass a fake.
abstract class GarminSource {
  bool get signedIn;

  /// Fetch every calendar day from [start] to [end] inclusive (`YYYY-MM-DD`).
  /// Workouts whose id is in [skipActivityIds] are listed without re-fetching
  /// their HR stream.
  Future<GarminFetchResult> fetchRange(
    String start,
    String end, {
    Set<String> skipActivityIds = const {},
    bool strictNocturnalOnly = true,
  });
}

class GarminConnectClient implements GarminSource {
  GarminConnectClient({
    required GarminTokenStore store,
    http.Client? httpClient,
    Future<void> Function(Duration)? retryDelay,
    DateTime Function()? clock,
    this.requestSpacing = const Duration(milliseconds: 250),
  })  : _store = store,
        _http = httpClient ?? http.Client(),
        _retryDelay = retryDelay ?? _defaultDelay,
        _now = clock ?? DateTime.now,
        _tokens = store.read();

  static Future<void> _defaultDelay(Duration d) => Future<void>.delayed(d);

  static const _ssoHost = 'https://sso.garmin.com';
  static const _diTokenUrl =
      'https://diauth.garmin.com/di-oauth2-service/oauth/token';
  static const _connectApi = 'https://connectapi.garmin.com';
  static const _iosSsoClientId = 'GCM_IOS_DARK';
  static const _iosServiceUrl = 'https://mobile.integration.garmin.com/gcm/ios';
  static const _iosLoginUa = 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148';
  static const _diGrantType =
      'https://connectapi.garmin.com/di-oauth2-service/oauth/grant/service_ticket';
  static const _diClientIds = [
    'GARMIN_CONNECT_MOBILE_ANDROID_DI_2025Q2',
    'GARMIN_CONNECT_MOBILE_ANDROID_DI_2024Q4',
    'GARMIN_CONNECT_MOBILE_ANDROID_DI',
    'GARMIN_CONNECT_MOBILE_IOS_DI',
  ];
  static const _timeout = Duration(seconds: 25);
  static const _maxRetries = 2;

  /// Longest Retry-After the client waits out; a longer one aborts the sync.
  static const maxRetryAfter = Duration(seconds: 10);

  /// Minimum gap between two Connect API requests, so a long sync trickles
  /// instead of bursting hundreds of requests at Garmin.
  final Duration requestSpacing;
  DateTime? _lastApiRequest;

  final GarminTokenStore _store;
  final http.Client _http;
  final Future<void> Function(Duration) _retryDelay;
  final DateTime Function() _now;
  GarminTokens? _tokens;
  _PendingMfa? _pendingMfa;
  Future<void>? _refreshInFlight;

  @override
  bool get signedIn => _tokens != null;
  bool get awaitingMfa => _pendingMfa != null;

  void close() => _http.close();

  /// Strip bearer/basic credentials, token fields, cookies and e-mail
  /// addresses (and [displayName]) from diagnostic text.
  static String redactSensitive(String raw, {String? displayName}) {
    var out = raw;
    if (displayName != null && displayName.isNotEmpty) {
      out = out.replaceAll(displayName, '<user>');
    }
    out = out.replaceAll(
        RegExp(r'Bearer\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false),
        'Bearer <redacted>');
    out = out.replaceAll(
        RegExp(r'Basic\s+[A-Za-z0-9+/=]+', caseSensitive: false),
        'Basic <redacted>');
    out = out.replaceAll(
        RegExp(r'[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'), '<email>');
    out = out.replaceAllMapped(
      RegExp(
        r'(di_token|di_refresh_token|access_token|refresh_token|password|Cookie)["\s:=]+[^\s",;}]+',
        caseSensitive: false,
      ),
      (m) => '${m[1]}=<redacted>',
    );
    return out;
  }

  Map<String, String> _nativeHeaders([Map<String, String>? extra]) => {
        'User-Agent': 'GCM-Android-5.23',
        'X-Garmin-User-Agent': 'com.garmin.android.apps.connectmobile/5.23; ; '
            'Google/sdk_gphone64_arm64/google; Android/33; Dalvik/2.1.0',
        'X-Garmin-Paired-App-Version': '10861',
        'X-Garmin-Client-Platform': 'Android',
        'X-App-Ver': '10861',
        'X-Lang': 'de',
        'X-GCExperience': 'GC5',
        'Accept-Language': 'de-DE,de;q=0.9,en-US;q=0.8',
        ...?extra,
      };

  static String _basicAuth(String clientId) =>
      'Basic ${base64.encode(utf8.encode('$clientId:'))}';

  void _save(GarminTokens t) {
    _store.write(t);
    _tokens = t;
  }

  void signOut() {
    _store.clear();
    _tokens = null;
    _pendingMfa = null;
  }

  // -------------------------------------------------------------------------
  // Sign-in paths

  /// Verify a token JSON against Garmin before storing it. A failing import
  /// leaves the stored session untouched.
  Future<GarminUserMeta> importTokenJson(String rawJson) async {
    final parsed = GarminTokens.tryParse(rawJson);
    if (parsed == null) {
      throw const GarminAuthException(
          'Invalid token JSON. Expected di_token, di_refresh_token and di_client_id.');
    }
    final candidateStore = MemoryTokenStore(parsed);
    final candidate = GarminConnectClient(
      store: candidateStore,
      httpClient: _http,
      retryDelay: _retryDelay,
      clock: _now,
    );
    final meta = await candidate.fetchUserMeta(strictAuth: true);
    if (meta.displayName == null || meta.displayName!.trim().isEmpty) {
      throw const GarminAuthException('Garmin could not confirm the account.');
    }
    // The candidate may have refreshed (and rotated) the tokens meanwhile.
    _save(candidateStore.read()!.copyWith(displayName: meta.displayName));
    return meta;
  }

  /// Sign in with e-mail and password via Garmin's mobile SSO and exchange
  /// the service ticket for DI OAuth2 tokens. Throws [GarminMfaRequired] when
  /// Garmin wants a 2FA code; finish with [submitMfa].
  Future<GarminUserMeta> signIn(String email, String password) async {
    final cookies = <String, String>{};
    final signInUri = Uri.parse('$_ssoHost/mobile/sso/en_US/sign-in').replace(
      queryParameters: {'clientId': _iosSsoClientId, 'service': _iosServiceUrl},
    );
    final http.Response getRes;
    try {
      getRes = await _http.get(signInUri, headers: {
        'User-Agent': _iosLoginUa,
        'Accept':
            'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'en-US,en;q=0.9',
      }).timeout(_timeout);
    } catch (e) {
      throw _mapTransportError(e, context: 'Garmin login');
    }
    _absorbCookies(cookies, getRes.headers);
    if (getRes.statusCode == 403 || getRes.statusCode == 429) {
      throw GarminAuthException(
        'Garmin SSO blocked the request (HTTP ${getRes.statusCode}). '
        'Import a token JSON instead, or try again later.',
        statusCode: getRes.statusCode,
        isRateLimit: getRes.statusCode == 429,
      );
    }

    final loginUri = Uri.parse('$_ssoHost/mobile/api/login').replace(
      queryParameters: {'clientId': _iosSsoClientId, 'service': _iosServiceUrl},
    );
    final http.Response postRes;
    try {
      postRes = await _http
          .post(
            loginUri,
            headers: {
              'User-Agent': _iosLoginUa,
              'Accept': 'application/json, text/plain, */*',
              'Content-Type': 'application/json',
              'Origin': _ssoHost,
              'Referer': signInUri.toString(),
              if (cookies.isNotEmpty) 'Cookie': _cookieHeader(cookies),
            },
            body: jsonEncode({
              'username': email.trim(),
              'password': password,
              'rememberMe': true,
              'captchaToken': '',
            }),
          )
          .timeout(_timeout);
    } catch (e) {
      throw _mapTransportError(e, context: 'Garmin login');
    }
    _absorbCookies(cookies, postRes.headers);
    if (postRes.statusCode == 403 || postRes.statusCode == 429) {
      throw GarminAuthException(
        'Garmin temporarily blocked the login (HTTP ${postRes.statusCode}). '
        'Try again later or import a token JSON.',
        statusCode: postRes.statusCode,
        isRateLimit: postRes.statusCode == 429,
      );
    }
    if (postRes.statusCode >= 500) {
      throw GarminAuthException(
        'Garmin login server unavailable (HTTP ${postRes.statusCode}).',
        statusCode: postRes.statusCode,
        isServerError: true,
      );
    }
    final body = _decodeJsonMap(postRes.body);
    final status = (body?['responseStatus'] as Map?)?['type']?.toString() ?? '';
    if (status == 'MFA_REQUIRED') {
      _pendingMfa = _PendingMfa(
        cookies: cookies,
        referer: signInUri.toString(),
        createdAt: _now(),
      );
      throw const GarminMfaRequired();
    }
    final ticket = body?['serviceTicketId']?.toString();
    if (ticket == null || ticket.isEmpty) {
      final bad = postRes.statusCode == 401 || status == 'INVALID_CREDENTIALS';
      throw GarminAuthException(
        bad
            ? 'Garmin Connect rejected the e-mail or password.'
            : 'Sign-in failed (HTTP ${postRes.statusCode}).',
        statusCode: postRes.statusCode,
        isInvalidCredentials: bad,
      );
    }
    return _finishLogin(ticket);
  }

  /// Complete a pending 2FA challenge. [method] is `email`, `sms` or `totp`.
  Future<GarminUserMeta> submitMfa(String code, {String method = 'email'}) async {
    final pending = _pendingMfa;
    if (pending == null ||
        _now().difference(pending.createdAt) > const Duration(minutes: 5)) {
      _pendingMfa = null;
      throw const GarminAuthException('The 2FA session expired. Sign in again.');
    }
    final uri = Uri.parse('$_ssoHost/mobile/api/mfa/verifyCode').replace(
      queryParameters: {'clientId': _iosSsoClientId, 'service': _iosServiceUrl},
    );
    final http.Response res;
    try {
      res = await _http
          .post(
            uri,
            headers: {
              'User-Agent': _iosLoginUa,
              'Accept': 'application/json, text/plain, */*',
              'Content-Type': 'application/json',
              'Origin': _ssoHost,
              'Referer': pending.referer,
              if (pending.cookies.isNotEmpty)
                'Cookie': _cookieHeader(pending.cookies),
            },
            body: jsonEncode({
              'mfaMethod': method,
              'mfaVerificationCode': code.trim(),
              'rememberMyBrowser': true,
              'reconsentList': const [],
              'mfaSetup': false,
            }),
          )
          .timeout(_timeout);
    } catch (e) {
      throw _mapTransportError(e, context: '2FA');
    }
    if (res.statusCode == 429) {
      throw const GarminAuthException('Too many 2FA attempts (HTTP 429).',
          statusCode: 429, isRateLimit: true);
    }
    final ticket = _decodeJsonMap(res.body)?['serviceTicketId']?.toString();
    if (ticket == null || ticket.isEmpty) {
      throw GarminAuthException(
          '2FA code not accepted (HTTP ${res.statusCode}).',
          statusCode: res.statusCode,
          isInvalidCredentials: true);
    }
    _pendingMfa = null;
    return _finishLogin(ticket);
  }

  Future<GarminUserMeta> _finishLogin(String ticket) async {
    await _exchangeServiceTicket(ticket);
    final meta = await fetchUserMeta(strictAuth: true);
    if (meta.displayName != null && _tokens != null) {
      _save(_tokens!.copyWith(displayName: meta.displayName));
    }
    return meta;
  }

  Future<void> _exchangeServiceTicket(String ticket) async {
    for (final clientId in _diClientIds) {
      final http.Response res;
      try {
        res = await _http
            .post(
              Uri.parse(_diTokenUrl),
              headers: _nativeHeaders({
                'Authorization': _basicAuth(clientId),
                'Accept': 'application/json,text/html;q=0.9,*/*;q=0.8',
                'Content-Type': 'application/x-www-form-urlencoded',
                'Cache-Control': 'no-cache',
              }),
              body: {
                'client_id': clientId,
                'service_ticket': ticket,
                'grant_type': _diGrantType,
                'service_url': _iosServiceUrl,
              },
            )
            .timeout(_timeout);
      } catch (e) {
        throw _mapTransportError(e);
      }
      if (res.statusCode >= 200 && res.statusCode < 300) {
        final j = _decodeJsonMap(res.body);
        final access = j?['access_token']?.toString();
        final refresh = j?['refresh_token']?.toString();
        if (access != null && access.isNotEmpty && refresh != null && refresh.isNotEmpty) {
          _save(GarminTokens(
            diToken: access,
            diRefreshToken: refresh,
            diClientId: clientId,
            expiresAtSec: _expiry(j?['expires_in']),
          ));
          return;
        }
      }
    }
    throw const GarminAuthException('Garmin DI token exchange failed.');
  }

  int? _expiry(Object? expiresIn) {
    final secs = _number(expiresIn)?.toInt();
    if (secs == null) return null;
    return _now().millisecondsSinceEpoch ~/ 1000 + secs;
  }

  // -------------------------------------------------------------------------
  // Refresh + authenticated GET

  /// Single-flight refresh so concurrent calls never burn a rotating refresh
  /// token twice.
  Future<void> _refresh() =>
      _refreshInFlight ??= _doRefresh().whenComplete(() => _refreshInFlight = null);

  Future<void> _doRefresh() async {
    final cur = _tokens;
    if (cur == null) {
      throw const GarminAuthException('Not signed in to Garmin Connect.');
    }
    final http.Response res;
    try {
      res = await _http
          .post(
            Uri.parse(_diTokenUrl),
            headers: _nativeHeaders({
              'Authorization': _basicAuth(cur.diClientId),
              'Accept': 'application/json',
              'Content-Type': 'application/x-www-form-urlencoded',
              'Cache-Control': 'no-cache',
            }),
            body: {
              'grant_type': 'refresh_token',
              'client_id': cur.diClientId,
              'refresh_token': cur.diRefreshToken,
            },
          )
          .timeout(_timeout);
    } catch (e) {
      throw _mapTransportError(e);
    }
    if (res.statusCode == 429 || res.statusCode >= 500) {
      throw GarminAuthException(
        'Garmin cannot extend the session right now (HTTP ${res.statusCode}).',
        statusCode: res.statusCode,
        isRateLimit: res.statusCode == 429,
        isServerError: res.statusCode >= 500,
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw GarminAuthException(
        'Garmin session expired (HTTP ${res.statusCode}). Sign in again '
        '(`health_mcp login` or `health_mcp import-tokens`).',
        statusCode: res.statusCode,
      );
    }
    final j = _decodeJsonMap(res.body);
    final access = j?['access_token']?.toString();
    if (access == null || access.isEmpty) {
      throw const GarminAuthException('Garmin refresh returned no token.');
    }
    _save(cur.copyWith(
      diToken: access,
      diRefreshToken: j?['refresh_token']?.toString() ?? cur.diRefreshToken,
      expiresAtSec: _expiry(j?['expires_in']) ?? cur.expiresAtSec,
    ));
  }

  GarminAuthException _mapTransportError(Object error,
      {String context = 'Garmin Connect'}) {
    if (error is GarminAuthException) return error;
    if (error is TimeoutException) {
      return GarminAuthException('Timeout talking to $context.', isTimeout: true);
    }
    if (error is SocketException) {
      return const GarminAuthException('No connection to Garmin Connect.',
          isOffline: true);
    }
    if (error is http.ClientException) {
      final msg = error.message.toLowerCase();
      if (msg.contains('socket') ||
          msg.contains('failed host lookup') ||
          msg.contains('network is unreachable') ||
          msg.contains('connection refused')) {
        return const GarminAuthException('No connection to Garmin Connect.',
            isOffline: true);
      }
      return GarminAuthException('Network error talking to $context.');
    }
    return GarminAuthException('Connection error talking to $context.');
  }

  /// How long to wait before retrying, or null when Garmin asks for more than
  /// [maxRetryAfter] (the caller then gives up instead of retrying).
  Duration? _retryWait(http.Response? res, int attempt) {
    final header = res?.headers['retry-after']?.trim();
    if (header != null && header.isNotEmpty) {
      Duration? asked;
      final secs = int.tryParse(header);
      if (secs != null) {
        asked = Duration(seconds: secs);
      } else {
        try {
          asked = HttpDate.parse(header).difference(_now().toUtc());
        } on FormatException {
          asked = null;
        }
      }
      if (asked != null) {
        if (asked > maxRetryAfter) return null;
        return asked < const Duration(seconds: 1) ? const Duration(seconds: 1) : asked;
      }
    }
    return Duration(milliseconds: 1200 * (attempt + 1));
  }

  Future<void> _spaceRequests() async {
    final last = _lastApiRequest;
    if (last != null && requestSpacing > Duration.zero) {
      final gap = requestSpacing - _now().difference(last);
      if (gap > Duration.zero) await _retryDelay(gap);
    }
    _lastApiRequest = _now();
  }

  Future<dynamic> _apiGet(String path,
      {Map<String, String>? query, bool allowRefresh = true}) async {
    final cur = _tokens;
    if (cur == null) {
      throw const GarminAuthException('Not signed in to Garmin Connect.');
    }
    if (allowRefresh && cur.isExpiringSoon(_now())) await _refresh();

    for (var attempt = 0; attempt <= _maxRetries; attempt++) {
      await _spaceRequests();
      final active = _tokens!;
      final uri = Uri.parse('$_connectApi$path').replace(queryParameters: query);
      final http.Response res;
      try {
        res = await _http
            .get(uri,
                headers: _nativeHeaders({
                  'Authorization': 'Bearer ${active.diToken}',
                  'Accept': 'application/json',
                }))
            .timeout(_timeout);
      } on TimeoutException catch (e) {
        if (attempt < _maxRetries) {
          await _retryDelay(_retryWait(null, attempt)!);
          continue;
        }
        throw _mapTransportError(e);
      } catch (e) {
        throw _mapTransportError(e);
      }

      final code = res.statusCode;
      if (code == 401 && allowRefresh) {
        await _refresh();
        return _apiGet(path, query: query, allowRefresh: false);
      }
      if (code == 401 || code == 403) {
        throw GarminAuthException(
            'Garmin authentication failed (HTTP $code). Sign in again.',
            statusCode: code);
      }
      if (code == 429) {
        final wait = _retryWait(res, attempt);
        if (wait != null && attempt < _maxRetries) {
          await _retryDelay(wait);
          continue;
        }
        throw const GarminAuthException(
            'Garmin rate limit reached (HTTP 429). Try again in a few minutes.',
            statusCode: 429,
            isRateLimit: true);
      }
      if (code == 500 || code == 502 || code == 503 || code == 504) {
        final wait = _retryWait(res, attempt);
        if (wait == null) {
          // Garmin asked for a long pause: stop the whole sync, like a 429.
          throw GarminAuthException(
              'Garmin asked to retry later (HTTP $code, Retry-After '
              '${res.headers['retry-after']}). Try again in a few minutes.',
              statusCode: code,
              isRateLimit: true);
        }
        if (attempt < _maxRetries) {
          await _retryDelay(wait);
          continue;
        }
        throw GarminAuthException('Garmin server unavailable (HTTP $code).',
            statusCode: code, isServerError: true);
      }
      if (code >= 500) {
        throw GarminAuthException('Garmin server error (HTTP $code).',
            statusCode: code, isServerError: true);
      }
      if (code == 204 || code == 404) return null;
      if (code < 200 || code >= 300) {
        throw GarminAuthException('Garmin API error $code.', statusCode: code);
      }
      if (res.body.trim().isEmpty) return null;
      try {
        return jsonDecode(res.body);
      } on FormatException {
        throw const FormatException('Invalid response from Garmin Connect.');
      }
    }
    return null;
  }

  Future<GarminUserMeta> fetchUserMeta({bool strictAuth = false}) async {
    String? displayName;
    String? gender;
    double? weightKg;
    double? heightCm;
    int? ageYears;
    String? watchModel;

    try {
      final social = await _apiGet('/userprofile-service/socialProfile');
      if (social is Map) displayName = social['displayName']?.toString();
    } catch (_) {
      if (strictAuth) rethrow;
    }
    try {
      final settings =
          await _apiGet('/userprofile-service/userprofile/user-settings');
      if (settings is Map && settings['userData'] is Map) {
        final ud = settings['userData'] as Map;
        gender = ud['gender']?.toString().toLowerCase();
        final wg = _number(ud['weight']);
        if (wg != null && wg > 0) weightKg = wg > 500 ? wg / 1000.0 : wg;
        final hc = _number(ud['height']);
        if (hc != null && hc > 0) heightCm = hc;
        final birth = DateTime.tryParse(ud['birthDate']?.toString() ?? '');
        if (birth != null) {
          final now = _now();
          var age = now.year - birth.year;
          if (now.month < birth.month ||
              (now.month == birth.month && now.day < birth.day)) {
            age--;
          }
          if (age > 0 && age < 120) ageYears = age;
        }
      }
    } on GarminAuthException {
      if (strictAuth) rethrow;
    } catch (_) {}
    try {
      final devices = await _apiGet('/device-service/deviceregistration/devices');
      if (devices is List && devices.isNotEmpty && devices.first is Map) {
        watchModel = (devices.first as Map)['productDisplayName']?.toString();
      }
    } on GarminAuthException {
      if (strictAuth) rethrow;
    } catch (_) {}

    if (displayName != null && _tokens != null && _tokens!.displayName != displayName) {
      _save(_tokens!.copyWith(displayName: displayName));
    }
    return GarminUserMeta(
      displayName: displayName,
      gender: gender,
      weightKg: weightKg,
      heightCm: heightCm,
      ageYears: ageYears,
      watchModel: watchModel,
    );
  }

  // -------------------------------------------------------------------------
  // Data

  @override
  Future<GarminFetchResult> fetchRange(
    String start,
    String end, {
    Set<String> skipActivityIds = const {},
    bool strictNocturnalOnly = true,
  }) async {
    // UTC midnight: day arithmetic must not drift across DST changes.
    final startDt = DateTime.parse('${start}T00:00:00Z');
    final endDt = DateTime.parse('${end}T00:00:00Z');
    final dayCount = endDt.difference(startDt).inDays + 1;
    if (dayCount <= 0) {
      throw ArgumentError('end ($end) is before start ($start)');
    }
    final meta = await fetchUserMeta(strictAuth: true);
    final name = meta.displayName ?? _tokens?.displayName;
    if (name == null || name.isEmpty) {
      throw const GarminAuthException('Could not load the Garmin profile.');
    }
    final dn = Uri.encodeComponent(name);
    final partialErrors = <String>[];
    final fetchedAt = _now().millisecondsSinceEpoch;

    // 1. Activities in range (+ HR streams for new ones).
    final workoutsByDate = <String, List<GarminWorkoutInput>>{};
    var workoutsFetched = 0;
    final rawActs = await _tolerant('activities', null, partialErrors, () {
      return _apiGet('/activitylist-service/activities/search/activities',
          query: {'startDate': start, 'endDate': end, 'start': '0', 'limit': '100'});
    });
    if (rawActs is List) {
      for (final act in rawActs) {
        if (act is! Map) continue;
        final startLocal = act['startTimeLocal']?.toString() ?? '';
        if (startLocal.length < 10) continue;
        final dayKey = startLocal.substring(0, 10);
        if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(dayKey)) continue;
        final actId = act['activityId']?.toString();
        final beginMs = _number(act['beginTimestamp'])?.round() ?? 0;
        final durSec = _number(act['duration']) ?? 0.0;
        if (beginMs <= 0 || durSec <= 0 || durSec > 86400 * 365) {
          partialErrors.add('activities@$dayKey:invalid');
          continue;
        }
        final hr = <GarminTimedValue>[];
        if (actId != null && !skipActivityIds.contains(actId)) {
          final det = await _tolerant('activity_hr', dayKey, partialErrors, () {
            return _apiGet('/activity-service/activity/$actId/details',
                query: {'maxChartSize': '4000'});
          });
          if (det is Map<String, dynamic>) hr.addAll(extractActivityHr(det));
        }
        workoutsFetched++;
        final type = act['activityType'];
        (workoutsByDate[dayKey] ??= []).add(GarminWorkoutInput(
          id: actId,
          sport: ((type is Map ? type['typeKey'] : null) ?? 'other').toString(),
          startMs: beginMs,
          endMs: beginMs + (durSec * 1000.0).round(),
          hrSeries: hr,
          garminCaloriesKcal: _number(act['calories']),
          distanceMeters: _number(act['distance']),
          avgHr: _number(act['averageHR']),
          maxHr: _number(act['maxHR']),
        ));
      }
    }

    // 2. Per-day wellness endpoints.
    final out = <DayRecord>[];
    var sleepDays = 0, hrvDays = 0, hrDays = 0;
    for (var i = 0; i < dayCount; i++) {
      final date = formatDate(startDt.add(Duration(days: i)));
      final errStart = partialErrors.length;
      Future<Map<String, dynamic>?> day(String stream, String path,
              [Map<String, String>? q]) async =>
          switch (await _tolerant(stream, date, partialErrors,
              () => _apiGet(path, query: q))) {
            final Map<String, dynamic> m => m,
            _ => null,
          };

      final summary = await day('summary',
          '/usersummary-service/usersummary/daily/$dn', {'calendarDate': date});
      final heartRates = await day('hr',
          '/wellness-service/wellness/dailyHeartRate/$dn', {'date': date});
      final hrv = await day('hrv', '/hrv-service/hrv/$date');
      final sleep = await day('sleep',
          '/wellness-service/wellness/dailySleepData/$dn',
          {'date': date, 'nonSleepBufferMinutes': '60'});
      final respiration =
          await day('respiration', '/wellness-service/wellness/daily/respiration/$date');
      final rawTr = await _tolerant('training_readiness', date, partialErrors,
          () => _apiGet('/metrics-service/metrics/trainingreadiness/$date'));
      Map<String, dynamic>? tr;
      if (rawTr is List && rawTr.isNotEmpty) {
        final maps = rawTr.whereType<Map<String, dynamic>>();
        tr = maps.where((m) => m['inputContext'] == 'AFTER_WAKEUP_RESET').firstOrNull ??
            maps.firstOrNull;
      } else if (rawTr is Map<String, dynamic>) {
        tr = rawTr;
      }

      if (partialErrors.length - errStart >= 6 &&
          summary == null &&
          heartRates == null &&
          sleep == null &&
          hrv == null) {
        throw const GarminAuthException(
            'Garmin Connect is unavailable (every endpoint failed for a day).',
            isServerError: true);
      }

      final input = GarminDayInput.fromGarminConnectJson(
        date: date,
        summary: summary,
        heartRates: heartRates,
        hrv: hrv,
        sleep: sleep,
        respiration: respiration,
        trainingReadiness: tr,
        workouts: workoutsByDate[date] ?? const [],
        strictNocturnalOnly: strictNocturnalOnly,
      );
      if ((input.sleep?.effectiveSleepSec ?? 0) > 0) sleepDays++;
      if (input.hrvNightlyMs != null || input.hrv5MinSeries.isNotEmpty) hrvDays++;
      if (input.hrSeries.isNotEmpty) hrDays++;
      final extras = extractGarminExtras(
          summary: summary, hrv: hrv, sleep: sleep, trainingReadiness: tr);
      if (input.hasObservations || extras.isNotEmpty) {
        out.add(DayRecord(
          input: input,
          extras: extras,
          source: 'garmin_connect',
          fetchedAtMs: fetchedAt,
        ));
      }
    }
    return GarminFetchResult(
      out,
      meta,
      GarminSyncDiagnostics(
        syncedAtMs: fetchedAt,
        daysRequested: dayCount,
        daysReceived: out.length,
        fromDate: start,
        toDate: end,
        sleepDays: sleepDays,
        hrvDays: hrvDays,
        hrDays: hrDays,
        workoutsFetched: workoutsFetched,
        partialErrors: List.unmodifiable(partialErrors),
      ),
    );
  }

  /// Auth, offline and 429 abort; anything else on a single stream becomes a
  /// partial error and null.
  Future<dynamic> _tolerant(String stream, String? date, List<String> errors,
      Future<dynamic> Function() call) async {
    final label = date == null ? stream : '$stream@$date';
    try {
      return await call();
    } on GarminAuthException catch (e) {
      if (e.isOffline || e.isRateLimit || e.statusCode == 401 || e.statusCode == 403) {
        rethrow;
      }
      errors.add('$label:${e.isTimeout ? 'timeout' : e.statusCode != null ? 'http_${e.statusCode}' : 'error'}');
      return null;
    } on FormatException {
      errors.add('$label:parse');
      return null;
    }
  }

  static List<GarminTimedValue> extractActivityHr(Map<String, dynamic> details) {
    final descs = details['metricDescriptors'];
    final metrics = details['activityDetailMetrics'];
    if (descs is! List || metrics is! List) return const [];
    int? tsIdx;
    int? hrIdx;
    for (final d in descs) {
      if (d is! Map) continue;
      final key = (d['key'] ?? '').toString().toLowerCase();
      final idx = _number(d['metricsIndex'])?.toInt();
      if (idx == null || idx < 0) continue;
      if (key == 'directtimestamp' || key == 'timestamp') tsIdx = idx;
      if (key == 'directheartrate' || key == 'heartrate') hrIdx = idx;
    }
    if (tsIdx == null || hrIdx == null) return const [];
    final out = <GarminTimedValue>[];
    for (final row in metrics) {
      if (row is! Map || row['metrics'] is! List) continue;
      final vals = row['metrics'] as List;
      if (tsIdx < vals.length && hrIdx < vals.length) {
        final t = _number(vals[tsIdx]);
        final h = _number(vals[hrIdx]);
        if (t != null && t > 0 && h != null && h > 0 && h <= 250) {
          out.add(GarminTimedValue(t.round(), h));
        }
      }
    }
    return out;
  }

  static double? _number(Object? raw) {
    final n = raw is num ? raw.toDouble() : double.tryParse(raw?.toString() ?? '');
    return n != null && n.isFinite ? n : null;
  }

  static Map<String, dynamic>? _decodeJsonMap(String raw) {
    try {
      final d = jsonDecode(raw);
      return d is Map<String, dynamic> ? d : null;
    } catch (_) {
      return null;
    }
  }

  static void _absorbCookies(Map<String, String> jar, Map<String, String> headers) {
    final setCookie = headers['set-cookie'];
    if (setCookie == null || setCookie.isEmpty) return;
    for (final part in setCookie.split(RegExp(r',(?=\s*[^;=,\s]+=)'))) {
      final pair = part.split(';').first.trim();
      final eq = pair.indexOf('=');
      if (eq > 0) jar[pair.substring(0, eq).trim()] = pair.substring(eq + 1).trim();
    }
  }

  static String _cookieHeader(Map<String, String> jar) =>
      jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
}

class _PendingMfa {
  final Map<String, String> cookies;
  final String referer;
  final DateTime createdAt;
  const _PendingMfa({required this.cookies, required this.referer, required this.createdAt});
}

String formatDate(DateTime d) => '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';
