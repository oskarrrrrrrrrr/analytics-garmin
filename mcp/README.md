# health_mcp

An MCP server that gives Claude read access to your Garmin health data and to
the `openstrap_analytics` evaluations (recovery, sleep, strain, trends,
Körper-Check). It is written in Dart on the official
[`dart_mcp`](https://pub.dev/packages/dart_mcp) package and speaks **stdio**
(default) or **Streamable HTTP** (`serve --http`).

- Data source: a Garmin Connect sync with tokens that only this server uses,
  or a Garmin GDPR export ZIP.
- Local storage: tokens and settings in `~/.config/health-mcp/` (directory
  0700, files 0600), and a JSON cache with one file per day plus evaluations in
  `~/.local/share/health-mcp/`. Override the locations with
  `HEALTH_MCP_CONFIG_DIR` / `HEALTH_MCP_DATA_DIR` (XDG variables are honoured
  too).
- Read-only: every tool reads the cache. `sync_now` is the only one that
  changes anything, and it only refreshes that cache.
- Nothing personal belongs in the repo. Tokens, exports and the cache stay in
  the directories above.

## Tools

| Tool | What it returns |
| --- | --- |
| `get_today` | Recovery score with confidence and drivers, last night's sleep, strain target, Body Battery, stress, HRV, vitals, flags, Körper-Check light. Syncs first when the cache is older than an hour. |
| `get_koerper_check(date?)` | Körper-Check illness early warning for one night (green / yellow / red, reasons, confounders). Engine: openstrap_analytics `koerperCheck`. |
| `get_trend(metric, days=30)` | Stats (mean, median, min, max, last 7 vs. previous) plus a daily series. Above 62 days the series is weekly means. Metrics: `readiness hrv rhr resp_rate skin_temp spo2 sleep_hours sleep_performance sleep_efficiency deep_min rem_min sleep_score strain trimp ctl atl tsb body_battery_max body_battery_min body_battery_charge stress steps training_readiness`. |
| `get_sleep(days=7)` | Sleep per night: duration, bed and wake time, stages, efficiency, need, debt, Garmin score. |
| `get_workouts(days=14)` | Workouts: sport, start, duration, distance, HR, TRIMP, HR zones. |
| `get_day(date)` | Everything for one calendar day. |
| `sync_now(days?, force?)` | Pulls fresh data from Garmin Connect into the cache and re-evaluates. At most every 30 min, or every 10 min with `force` (hard floor); forced syncs over MCP fetch at most 14 days. |
| `coach_context(days=14, include_series=false)` | Coaching snapshot in the OpenStrap Coach export format (`exportGarminHistoryForCoach`), pivoted by date. |
| `get_status` | Days cached, date range, last sync and its errors, login state. |

Resources: `health://today` (Markdown daily summary) and `health://status`.

## Install (local, stdio)

Requires the Dart SDK (3.7 or newer).

```sh
cd mcp
./tool/install.sh                # compiles to ~/.local/bin/health_mcp
# or by hand:
dart pub get
dart compile exe bin/health_mcp.dart -o ~/.local/bin/health_mcp
```

The script only compiles. It does not register the server and does not edit
any settings file.

### Give the server Garmin access

Pick one. The server keeps **its own** token set: Garmin's refresh token
rotates on use, so a token set shared with the phone app logs one of the two
out at the first refresh.

```sh
health_mcp login                      # e-mail, password (not echoed), 2FA code if asked
health_mcp import-tokens ~/Downloads/tokens.json   # or: ... import-tokens - < FILE
health_mcp import-gdpr ~/Downloads/garmin-export.zip   # offline, no login needed
```

Keep token files and exports **outside the repo checkout** (`~/Downloads`, a
temp dir) and delete them after the import; the server keeps its own copy in
`~/.config/health-mcp/`. `.gitignore` catches the usual names
(`tokens.json`, `garmin_tokens*.json`, `http_bearer_token`, `.env`, ZIPs under
`mcp/`), but only as a safety net.

`import-tokens` expects `{"di_token": "...", "di_refresh_token": "...",
"di_client_id": "..."}`, the same shape the iOS app imports. It checks the
tokens against Garmin before it stores them. After that, `health_mcp sync`
pulls the last 30 days (`--days N`, at most 90 per run), and
`health_mcp status` shows what is cached.

Optional `~/.config/health-mcp/profile.json` overrides what Garmin reports:

```json
{"sex": "male", "age": 35, "max_hr": 190, "weight_kg": 75, "height_cm": 180, "sleep_need_min": 480}
```

### Register in Claude Code

```sh
claude mcp add --scope user health -- ~/.local/bin/health_mcp serve
```

Check it with `claude mcp list`. Inside Claude Code, `/mcp` shows the tools.

### Register in Claude Desktop

Add this to `~/Library/Application Support/Claude/claude_desktop_config.json`
(macOS), then restart Claude Desktop. Use the absolute path, because Desktop
does not expand `~`:

```json
{
  "mcpServers": {
    "health": {
      "command": "/Users/YOU/.local/bin/health_mcp",
      "args": ["serve"]
    }
  }
}
```

### Environment

| Variable | Effect |
| --- | --- |
| `HEALTH_MCP_CONFIG_DIR`, `HEALTH_MCP_DATA_DIR` | Move tokens / cache. |
| `HEALTH_MCP_AUTO_SYNC_MINUTES` | Cache age after which `get_today` syncs first (default 60, `0` = never). |
| `HEALTH_MCP_HTTP_TOKEN` | Bearer token for `serve --http`. Prefer the file written by `health_mcp http-token`. |
| `TZ` | Days are local calendar days. Set it on servers. |

### Try it without Claude

```sh
health_mcp call get_today
health_mcp call get_trend '{"metric": "hrv", "days": 60}'
```

## Streamable HTTP

```sh
health_mcp http-token          # creates ~/.config/health-mcp/http_bearer_token (0600) and prints it
health_mcp serve --http        # 127.0.0.1:8765, POST /mcp, GET /healthz
```

- The server refuses to start without a random token of at least 128 bits
  (32+ hex or 22+ base64url characters from a generator; passphrases are
  refused, also in `HEALTH_MCP_HTTP_TOKEN`). `--no-auth` is allowed only on a
  loopback address.

  > **Warning:** `--no-auth` is for a quick local test only. Never run it behind
  > Caddy or any other reverse proxy, tunnel or port forward. The proxy connects
  > from loopback, so the server would answer anyone who reaches the proxy, with
  > no token.
- `--allow-host NAME` restricts the `Host` header (set the public name behind
  a proxy). Bodies are capped at 1 MiB and must arrive within 30 s.
- Browser `Origin`s are rejected unless you allow them with `--allow-origin`.
- One session per `initialize` (`Mcp-Session-Id`, at most 16 sessions,
  closed after an hour idle). `DELETE /mcp` ends a session.
- Failed-auth throttle (noise filter only; the token's entropy is what
  protects): after 20 wrong tokens in 10 minutes from one address, further
  wrong tokens get `429`. The right token always passes.
- The subset implemented: POST returns JSON, notifications get `202`, and
  `GET /mcp` is `405` because the server never initiates a stream.

```sh
claude mcp add --transport http health http://127.0.0.1:8765/mcp \
  --header "Authorization: Bearer $(health_mcp http-token)"
```

For running it on a remote host (Oracle Cloud Always Free), see
[`docs/MCP-ORACLE.md`](../docs/MCP-ORACLE.md) and `deploy/`.

## Körper-Check

`get_koerper_check` and the `koerper_check` light in `get_today` come from the
Körper-Check engine in openstrap_analytics (`koerperCheck`,
`lib/src/garmin/koerper_check.dart`). It is active by default; nothing needs
to be switched on.

- The server reaches it only through the `KoerperCheckEngine` interface in
  `lib/src/service/koerper_hook.dart`.
  `defaultKoerperCheckEngine()` returns `GarminKoerperCheckEngine`
  (`lib/src/service/koerper_engine_garmin.dart`), which maps cached days onto
  `KoerperNight.fromGarminDay` and fills in the overnight Body Battery charge
  and sleep stress from the sleep payload.
- The answer is trimmed for chat: light (and raw light when damped),
  confidence, score, signals available, reasons, signals outside their range,
  signals still learning, confounders and likely cause.
- It needs about 30 nights of history before its baselines are ready; until
  then signals show up as `learning`.
- Without an engine (`null`), `get_koerper_check` falls back to
  `available: false` plus the illness signals analytics has anyway (RHR
  CUSUM, anomaly, temperature).

`test/koerper_engine_test.dart` checks that a healthy history is green and an
illness drift is red in both `get_koerper_check` and `get_today`.

## Garmin login, headless

- **Token refresh** is fully headless. The server refreshes its DI OAuth2
  token itself and stores the rotated refresh token atomically.
- **`health_mcp login`** runs without a browser, through Garmin's mobile SSO
  API, and handles 2FA by prompting for the code. Garmin can still refuse it,
  for example with Cloudflare challenges or rate limits on datacenter IPs. When
  that happens, the reliable route is to log in on a home machine and move the
  token set with `import-tokens -` over SSH. A token set that has been moved
  must not be used anywhere else afterwards.

## Development

```sh
cd mcp
dart pub get
dart analyze --fatal-infos
dart test        # tool tests on synthetic data, fake Garmin client, GDPR ZIP, HTTP, stdio smoke test
```

CI runs the same steps in the `mcp` job of `.github/workflows/test.yml`. The
library's root analysis excludes `mcp/`.
