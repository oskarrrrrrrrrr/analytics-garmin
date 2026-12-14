# Running health_mcp remotely (Oracle Cloud Always Free)

This is a deployment **plan** for the `health_mcp` server in `mcp/`. Nothing in
this repository provisions cloud resources. Files referenced here:

| File | Purpose |
| --- | --- |
| `mcp/deploy/Dockerfile` (+ `Dockerfile.dockerignore`) | Multi-stage image: `dart:stable` AOT build, `debian:bookworm-slim` runtime |
| `mcp/deploy/health-mcp.service` | Hardened systemd unit for the bare binary (alternative to Docker) |
| `mcp/deploy/Caddyfile` | TLS reverse proxy that forwards only `/mcp` and `/healthz` |

Statements marked **(verify before deploying)** are things that depend on
third-party products and may have changed; check them against the vendor's
current documentation.

**Short version:** the safest setup is the one with no network exposure. Run the
server locally over stdio. Go remote only if you really need it, and then prefer
Tailscale over a public port. See [Recommendation](#recommendation).

---

## 1. Architecture

```
 Claude Code (laptop / remote shell)          claude.ai / mobile (connector)
          |  HTTPS + Authorization: Bearer            |  needs OAuth 2.1 or authless,
          |                                           |  calls from Anthropic's cloud
          v                                           v   (not supported as-is, see §5)
 +-------------------------- Oracle VM (Ampere A1, Ubuntu) -------------------------+
 |  :443  Caddy  (Let's Encrypt, forwards only /mcp and /healthz, 1 MB body cap)    |
 |           |                                                                      |
 |           v  http://127.0.0.1:8765   (loopback only, never public)               |
 |  health_mcp serve --http   (Docker container or systemd service, non-root)       |
 |     config dir: garmin_tokens.json, http_bearer_token, profile.json  (0700/0600) |
 |     data dir:   days/*.json day cache, state.json                    (0700)      |
 |           |                                                                      |
 +-----------|----------------------------------------------------------------------+
             v  HTTPS (outbound only)
   connectapi.garmin.com / diauth.garmin.com  (Garmin DI OAuth2 bearer + refresh)
```

What runs where:

- **On the VM only:** the Garmin token set, the HTTP bearer secret, the day
  cache and the evaluation. Neither the client nor Caddy keeps health data.
- **On the client:** the URL and the bearer token, in the Claude Code config.
- **In transit:** tool results (health summaries) go over TLS to the client,
  and from there to the model provider as part of the conversation. That last
  step happens in every setup, including local stdio.

Transport facts (from `mcp/lib/src/server/http_transport.dart`):

- A request/response subset of Streamable HTTP. `POST /mcp` takes one JSON-RPC
  message and returns JSON. Notifications get `202`. `GET /mcp` returns `405`
  because there is no SSE stream. `DELETE /mcp` ends the session.
- Sessions use `Mcp-Session-Id`. At most 16 at once (the oldest is evicted).
  Sessions idle for more than 1 h are reaped.
- `GET /healthz` returns `ok`. It needs no auth and carries no data.
- Every `/mcp` call needs `Authorization: Bearer <token>`, compared in
  constant time. The token must come from a generator and carry at least 128
  bits: 32+ hex or 22+ base64url characters (`health_mcp http-token` makes 256
  bits). Passphrases are refused at start-up. The server refuses to start
  without a token unless you pass `--no-auth` on a loopback address.

  > **Warning:** `--no-auth` is for a quick local test only. Never run it behind
  > Caddy or any other reverse proxy, tunnel or port forward. The proxy connects
  > from loopback, so the server would answer anyone who reaches the proxy, with
  > no token.
- `--allow-host NAME` (repeatable) restricts the `Host` header of `/mcp` calls;
  set it to the public hostname behind Caddy. Others get `421`.
- Requests with an `Origin` header are rejected unless the origin is listed
  with `--allow-origin`. This is the DNS-rebinding guard. CLI clients send no
  Origin.
- Failed-auth throttle (a noise filter, not the security boundary; the token's
  entropy is): after 20 failed auth attempts in 10 min from one source address,
  further wrong tokens get `429` instead of `401`. The correct token is always
  accepted, so a flood of bad tokens cannot lock the real client out.
- The request body is capped at 1 MiB (`413`) and must arrive within 30 s
  (`408`). The default bind is `127.0.0.1:8765`.

CLI reference (from `mcp/bin/health_mcp.dart`):

```
health_mcp serve [--http --host H --port P --allow-origin O --allow-host NAME --no-auth]   # default port 8765
health_mcp import-tokens FILE|-  [--no-verify]
health_mcp login | import-gdpr ZIP [--overwrite] | sync [--days N] | status
health_mcp call TOOL [JSON] | http-token [--rotate]
env: HEALTH_MCP_CONFIG_DIR, HEALTH_MCP_DATA_DIR,
     HEALTH_MCP_AUTO_SYNC_MINUTES (default 60, <=0 disables),
     HEALTH_MCP_HTTP_TOKEN (overrides the token file; same entropy rule)
```

Tools: `get_today`, `get_day`, `get_sleep`, `get_workouts`, `get_trend`,
`get_koerper_check`, `coach_context` and `get_status` are read-only.
`sync_now` is the only tool that changes anything: it pulls data from Garmin
into the cache. No tool writes to the Garmin account. Syncs are rate-limited
so a chatty client cannot hammer Garmin: at most one attempt every 30 min, or
every 10 min with `force` (a hard floor, failed attempts count too); a forced
sync over MCP fetches at most 14 days; requests are spaced 250 ms apart; and a
`Retry-After` above 10 s aborts the sync instead of retrying.

---

## 2. Oracle Cloud Always Free sizing and cost

**(Verify before deploying.** Oracle changes these terms from time to time.)

- **Ampere A1 Flex (arm64):** up to 4 OCPU and 24 GB RAM in total across all A1
  instances. This is billed as 3,000 OCPU-hours and 18,000 GB-hours per month.
  The server needs very little: **1 OCPU / 6 GB is plenty**, and it leaves room
  for other things.
- **2 × AMD `VM.Standard.E2.1.Micro`:** 1/8 OCPU and 1 GB RAM each. That is
  enough to *run* the AOT binary. Build the image elsewhere, because a Dart
  build in 1 GB is tight.
- **Block storage:** 200 GB total for boot and block volumes. The default boot
  volume is about 47–50 GB. The day cache is a few MB.
- **Outbound data:** the free egress allowance is far above what this server
  uses.
- **Home region:** Always Free resources exist only in your home region, and
  you cannot change it later. `eu-frankfurt-1` keeps the data in the EU. It is
  also known for **"Out of host capacity"** errors when you create A1
  instances. Workarounds: retry later, try another availability domain, start
  with a smaller shape, or upgrade the account to Pay-As-You-Go (see below).
- **Idle reclamation:** Oracle may reclaim Always Free compute instances that
  stay idle over a 7-day window. The documented criteria are roughly: 95th
  percentile CPU < 20 %, network < 20 % and (A1 only) memory < 20 %. A personal
  MCP server is exactly that idle. **Upgrading the tenancy to Pay-As-You-Go
  exempts its instances from idle reclamation**, and it still costs $0 as long
  as you stay within the Always Free limits. Set a budget alert at a small
  amount (for example 1 USD) so a mistake is noticed.
- **Cost:** $0 within Always Free. Your own domain is optional. Caddy needs a
  **hostname** to get a Let's Encrypt certificate, so a bare IP does not work.
  Free options are a dynamic-DNS subdomain (DuckDNS-style services) or a
  subdomain of a domain you already own. With Tailscale (§6) you need no public
  hostname at all.

---

## 3. Step-by-step plan (Caddy + bearer, Claude Code client)

Hostnames, IPs and tokens below are placeholders.

1. **Create the VM.** Use Ubuntu 24.04 (or Oracle Linux) on `VM.Standard.A1.Flex`
   with 1 OCPU / 6 GB. Allow SSH **key** login only. Give it a public IPv4 only
   if you use Caddy; Tailscale does not need one for inbound traffic.
2. **Open the network minimally.**
   - VCN security list or NSG ingress: `22/tcp`, ideally from your own IP range
     only, and `443/tcp`. Open `80/tcp` only if you want HTTP-01 challenges or
     redirects. Caddy can get certificates over TLS-ALPN-01 on 443 alone
     **(verify before deploying)**.
   - Host firewall: Oracle's Ubuntu images ship their own iptables rules in
     `/etc/iptables/rules.v4`, which allow only SSH. Add an ACCEPT rule for 443
     there, *before* the final REJECT rule, and persist it **(verify before
     deploying)**. Do not open 8765 anywhere.
3. **Harden the OS.** Run `apt full-upgrade` and enable `unattended-upgrades`
   (security updates with automatic reboot at night). Set
   `PasswordAuthentication no` and `PermitRootLogin no` in sshd. Install
   fail2ban if 22 stays open to the world.
4. **Install the server**, either way:
   - **Docker:** `docker build -f mcp/deploy/Dockerfile -t health-mcp .` from the
     repo root, on the VM (arm64) or with `buildx --platform linux/arm64`.
   - **Binary:** build on an arm64 Linux machine (or the VM) with
     `cd mcp && dart pub get && dart compile exe bin/health_mcp.dart -o health_mcp`.
     Install it to `/opt/health-mcp/health_mcp` and use `mcp/deploy/health-mcp.service`.
5. **Give the server its own Garmin token set** (see §4: do not share it with
   another device). Pipe it over SSH stdin, so it never lands in a file, in
   `scp` temp files or in shell history. Keep the local token file outside any
   git checkout (e.g. in `~/Downloads` or a temp dir), never inside this repo:
   ```sh
   # Docker (volumes as in the Dockerfile comment)
   ssh vm 'docker run --rm -i -v health-mcp-config:/config -v health-mcp-data:/data \
           health-mcp import-tokens -' < garmin_tokens.json
   # systemd
   ssh vm 'sudo -u health-mcp env HEALTH_MCP_CONFIG_DIR=/etc/health-mcp \
           HEALTH_MCP_DATA_DIR=/var/lib/health-mcp /opt/health-mcp/health_mcp import-tokens -' \
       < garmin_tokens.json
   ```
   `import-tokens` checks the tokens against Garmin before it stores them with
   mode 0600. Delete the local file afterwards. Alternatively, run
   `health_mcp login` interactively on the VM. It asks for e-mail, password
   and 2FA, and that gives the server a fresh, independent token set.
6. **Seed the cache (optional):** run `health_mcp sync --days 30`, or
   `import-gdpr` with a Garmin export. Copy the export over and delete it
   afterwards.
7. **Generate the bearer token.** Run `health_mcp http-token` the same way as
   in step 5. It creates `http_bearer_token`, a 256-bit hex value with mode
   0600, and prints it. Copy it into your password manager.
8. **Run.**
   - Docker: `docker run -d --name health-mcp --restart unless-stopped -p 127.0.0.1:8765:8765 -v health-mcp-config:/config -v health-mcp-data:/data health-mcp`
   - systemd: `sudo systemctl enable --now health-mcp`

   Check with `curl -s http://127.0.0.1:8765/healthz`, which should print `ok`.
9. **Caddy.** Install it from the official repo. Put `mcp/deploy/Caddyfile` in
   `/etc/caddy/Caddyfile` with your hostname, then run
   `systemctl reload caddy`. Point the DNS A/AAAA record at the VM.
10. **Register the server in Claude Code:**
    ```sh
    claude mcp add --transport http health https://HOST/mcp \
      --header "Authorization: Bearer $TOKEN"
    ```
    This stores the token in plain text in the Claude Code config file. As an
    alternative, put the server in a `.mcp.json` with
    `"headers": {"Authorization": "Bearer ${HEALTH_MCP_TOKEN}"}` and keep the
    token in an environment variable. Claude Code expands `${VAR}` in
    `.mcp.json` **(verify before deploying)**.
11. **Smoke test:** in Claude Code, run `/mcp` to list the tools, then call
    `get_status`.

---

## 4. Security considerations

**Data class.** Heart rate, HRV, sleep, illness indicators ("Körper-Check")
and workouts are **health data**, a special category under GDPR Art. 9. For a
purely personal setup the household exemption (Art. 2(2)(c)) probably applies.
Still, treat a breach as serious: the data cannot be "rotated" like a password.
Oracle is your hosting processor. A Frankfurt home region keeps data at rest in
the EU.

**Threat model.**

| Threat | Mitigation |
| --- | --- |
| Internet scanner finds `/mcp` | Bearer token (256 bit; weak tokens are refused at start-up). The failed-auth throttle only cuts noise. Only `/mcp` and `/healthz` are routed. Port 8765 is never public. |
| Token leaks from the client machine or config | Rotate with `http-token --rotate` and restart. Keep the token out of shell history and dotfiles in git. |
| Browser-based attack (malicious page, DNS rebinding) | Requests with an Origin header are rejected unless allow-listed. Do not add `--allow-origin` unless you need it. |
| VM compromise (unpatched OS, weak SSH) | SSH keys only, unattended-upgrades, minimal open ports, non-root service with systemd/Docker isolation. |
| Garmin token theft | It gives **full read access to the Garmin account** and can be refreshed indefinitely. Keep it on the VM only (0600). See below. |
| Cloud provider or disk snapshot access | Inherent to hosting. If it is unacceptable, stay on local stdio. |
| Prompt injection via tool output | All tools are read-only except `sync_now`, which only pulls from Garmin. No tool can write to Garmin or the file system on request. |

**Bearer token handling.**
- Never put token files (`garmin_tokens.json`, `http_bearer_token`, `.env`)
  inside a git checkout; `.gitignore` catches the usual names, but only as a
  safety net.
- Use the file (`http_bearer_token`, 0600) rather than `HEALTH_MCP_HTTP_TOKEN`.
  If you do use the variable, it must meet the same 128-bit rule.
  Environment variables show up in `docker inspect`, in `/proc/<pid>/environ`
  for root, and in world-readable unit files.
- `health_mcp http-token` prints the token every time you run it. Run it in a
  private terminal.
- To rotate: `http-token --rotate`, then restart the service or container (the
  token is read once at startup), then update the client.
- **Throttle behind a proxy.** Behind Caddy, every request comes from the same
  address (`127.0.0.1`, or the Docker bridge gateway), so the
  20-failures-per-10-min throttle is effectively global. That is harmless: it only
  turns further wrong tokens into `429`, and the correct token still passes, so
  strangers cannot lock the real client out. Guessing a 256-bit token is not
  feasible either way. (The server does not read `X-Forwarded-For`, which is
  correct: that header can be spoofed.)

**Garmin token.** Garmin's DI OAuth2 refresh token **rotates**: each refresh
against `diauth.garmin.com` may return a new refresh token. The server saves
it atomically and refreshes single-flight. If two installations (a laptop
server and the VM, or a copy of the phone app's session) share one token set,
the first refresh invalidates the other's refresh token, and one of them gets
logged out. So give the VM **its own** token set: log in on the VM, or create a
fresh set for it and delete it everywhere else. Never copy the token set that
another device uses. To revoke the server's access, change the Garmin password
or sign out all sessions in the Garmin account, then delete
`garmin_tokens.json`.

**TLS only.** The server speaks plain HTTP and must only be reachable on
loopback. Caddy terminates TLS and sends HSTS. Do not publish the port as
`-p 8765:8765`, which binds all interfaces. Docker's iptables rules bypass
host firewalls like ufw.

**Logging.** The server logs startup and `request failed: <error>` lines to
stderr, which end up in journald or `docker logs`. It does not log request or
tool payloads. Garmin errors pass through a redactor that strips bearer, basic,
cookie, token fields and e-mail addresses. Caddy's access log is off in the
example config. If you enable it, it never contains bodies, and Caddy redacts
`Authorization` by default **(verify before deploying)**. Limit journald
retention (`MaxRetentionSec=`).

**Backups.** Prefer **none**. The cache can be rebuilt with `sync` or
`import-gdpr`, and the tokens with `login`/`import-tokens` and `http-token`.
If you back up, encrypt client-side (for example restic or age) before the
data leaves the VM. Oracle boot-volume backups are encrypted at rest with
Oracle-managed keys, but Oracle can still read them **(verify before
deploying)**. Wipe or terminate the VM and its volumes when you stop using it.

**Minimal surface.** Open only 443, plus 22 from your own IPs. Use a dedicated
non-root user, `ProtectSystem=strict` and related hardening (see the unit).
The container runs as UID 10001.

---

## 5. Claude clients and authentication

- **Claude Code:** remote HTTP MCP servers with custom headers work
  (`claude mcp add --transport http ... --header ...`). This deployment was
  built for this client.
- **Other MCP clients that allow custom headers** work the same way.
- **claude.ai custom connectors (web, Desktop, mobile):** remote connectors are
  added by URL. They support **authless** servers or **OAuth 2.1** (dynamic
  client registration / authorization-code flow). As far as known, there is no
  field for a static bearer header **(verify before deploying)**. Connector
  traffic also comes **from Anthropic's infrastructure**, not from your
  device, so the server must be reachable from the public internet, and IP
  allow-lists or Tailscale-only setups block it **(verify before deploying)**.
  This server implements bearer only, so it will **not** work as a claude.ai
  connector as-is. Authless is not an option for health data.
- **Options if you need claude.ai or mobile access:**
  1. Put an OAuth 2.1 authorization server in front of it, for example a
     small self-hosted one, or an identity provider with MCP-compatible OAuth
     plus a gateway that turns validated OAuth tokens into the upstream bearer.
     This is real work and a new attack surface.
  2. Use a managed edge that speaks MCP OAuth. Cloudflare offers OAuth for MCP
     servers through Workers and Access **(verify before deploying)**. The
     edge provider then sees the traffic.
  3. Accept the limitation: use Claude Code, which also runs on a remote shell
     you can reach from a phone (for example over SSH), and keep the server
     private.

---

## 6. Caddy + public port vs. Tailscale

| | Caddy + bearer (public 443) | Tailscale (no public port) |
| --- | --- | --- |
| Inbound exposure | 443 open to the internet | None; WireGuard mesh, the VM needs no inbound rule except UDP if you want direct connections |
| Auth layers | Bearer token | Tailnet device identity + ACLs, **plus** the bearer token (keep it on) |
| TLS | Let's Encrypt via Caddy | WireGuard encrypts the transport; `tailscale serve` can add HTTPS on a `*.ts.net` name |
| Hostname or domain | Needed | Not needed (MagicDNS) |
| Noise from scanners | Sees 401/429 traffic in logs | Not reachable by strangers |
| Claude Code on laptop | Works | Works if the laptop is on the tailnet |
| claude.ai connectors | Need OAuth (§5) | Do not work: Anthropic's cloud is not on your tailnet. Tailscale **Funnel** would make the server public again |
| Third party in the path | None besides Oracle | Tailscale coordination server (it sees metadata, not traffic) |

For Tailscale, bind the server to the VM's tailnet IP, or keep 127.0.0.1 and
use `tailscale serve --https=443 http://127.0.0.1:8765`
**(verify the exact `tailscale serve` syntax before deploying)**. Then close
443 in the security list entirely.

---

## Recommendation

1. **Default: local stdio.** `health_mcp serve` on your own machine, registered
   as a stdio server in Claude Code or Claude Desktop. No open port, no third
   host, and tokens and cache stay on your disk. Most of the time this is all
   you need.
2. **If you need remote access** (another machine, or a phone through a remote
   shell): Oracle A1 + **Tailscale**, with the bearer token left on. Use
   **Caddy + bearer** on public 443 only if some client cannot join the
   tailnet. Both work with Claude Code. Both cost $0 within Always Free. Upgrade
   to Pay-As-You-Go to avoid idle reclamation.
3. **Add an OAuth layer only if claude.ai or mobile connectors are a hard
   requirement.** It is the only path that needs public exposure *and* new
   auth infrastructure, so it has the highest risk and effort. Re-check
   Anthropic's current connector requirements first.

A remote server does not make the data more private than local stdio. It
makes it more reachable. Choose it for convenience, knowing that it adds one
more host to keep patched for as long as it runs.
