# Secure Forward-Proxy Ingress (TLS + client certificates on the proxy port)

Feature 029. The shared forward-proxy port (default 8888) accepts **TLS
connections alongside plain ones** — first-byte detection routes a TLS
ClientHello into a TLS-termination path while plain HTTP/1.1 and h2c traffic
behave exactly as before. Clients can authenticate with a **registered client
certificate** presented during the TLS handshake, instead of (or in addition
to) proxy credentials.

Phase 1 of a two-phase plan. Phase 2, the companion relay that speaks this
protocol (`reactive-proxy-secure-relay`), exists and is described under
[Channel auth for the companion relay](#channel-auth-for-the-companion-relay-rpsr1)
below.

## Licensing

Two flags, deliberately split:

| Feature | Tier | Covers |
| --- | --- | --- |
| `:secure_ingress` | **free** | TLS on the proxy port, the endpoint certificate (operator-provided or in-app generated), and client-certificate authentication — registering, generating, and authenticating with access certificates |
| `:secure_relay` | licensed | the companion relay's `rpsr/1` channel auth: connection-wide identity from a preamble, real-client attribution, and per-connection auth for inner protocols that cannot carry a header (h2c, raw tunnels) |

Encrypting the hop to the proxy is hygiene, so it is free: paywalling it
would only push installs into sending `Proxy-Authorization` passwords in
cleartext. The relay is a separate deployable component with fleet-scale
reach, and that is what the licence buys.

The gate is the **ALPN token**, in `Proxy.SecureIngress`: an unlicensed
installation does not offer `rpsr/1`.

What an unlicensed install does to a real relay is *degrade* it, not break
it. The companion relay advertises `["rpsr/1", "http/1.1"]`, so it negotiates
`http/1.1` and keeps relaying bytes exactly as it did before feature 030 —
and it says so, logging one downgrade warning per streak when channel
credentials are configured. What it loses is what the licence buys: no
connection-wide identity (auth reverts to per-request `Proxy-Authorization`,
which h2c and raw tunnels cannot carry, so `auth_match: :all` users are
refused there) and no real-client attribution (connections are recorded
against the relay's own address). A client that offers *only* `rpsr/1` gets a
`no_application_protocol` TLS alert.

Both flags are read from the boot snapshot (`feature_enabled_at_boot?/1`), so
a licence change takes effect on restart; the boot logs name which side is
active.

## Enabling TLS on the proxy port

TLS is off until all three hold:

1. The `:secure_ingress` licensing feature is enabled. **It is free** — on by
   default on every installation, licensed or not, so no install is ever
   pushed into sending proxy credentials in cleartext. (Client-certificate
   auth is part of this and equally free; the separately licensed piece is
   the companion relay — see [Licensing](#licensing) below.) An operator can
   still force it off with
   `config :reactive_proxy, :features, %{secure_ingress: false}`.
2. An **endpoint certificate** exists. Two sources, in priority order:

   - **Operator-provisioned** (the real-CA / production path):

     | Env var | Meaning |
     | --- | --- |
     | `SECURE_INGRESS_CERTFILE` | PEM file with the endpoint certificate (chain allowed) |
     | `SECURE_INGRESS_KEYFILE` | PEM file with its private key (unencrypted) |
     | `SECURE_INGRESS_PLAINTEXT` | `allow` (default) or `deny` — see below |
     | `SECURE_INGRESS_HOSTNAMES` | comma-separated SANs for the *generated* cert (default `localhost`) |

     When both file vars are set they always win, and in-app generation is
     skipped entirely.

   - **In-app generated** (the default when the env vars are unset): on the
     first licensed boot the server generates a self-signed RSA-2048
     endpoint certificate (SANs from `SECURE_INGRESS_HOSTNAMES`), stores it
     installation-wide in the database with the private key encrypted at
     rest (the tenant/server-certificate Vault pattern), and materializes
     cert + key to 0600 files per node. Every node presents the same
     identity, and it survives restarts. Download the public PEM for
     pinning from `GET /api/certificates/endpoint/download`
     (authenticated). Boot logs name which source is active.

     The generated certificate is valid for one year and **auto-renews**
     within 30 days of expiry (checked at boot and every four hours by
     `CertificateExpiryChecker`). Renewal reuses the **same keypair**, so
     public-key pins (`curl --pinnedpubkey`) keep working across renewals
     — but a renewal reissues the certificate itself, so clients pinning
     the certificate file (`curl --proxy-cacert`) must re-download the
     PEM after it renews. The renewal is announced with a warning-level
     log line naming exactly that.

     ⚠️ **Set `SECURE_INGRESS_HOSTNAMES` before the first boot.** The
     certificate is generated once and then only reissued for expiry
     renewal — provisioning no-ops while a current active row exists — so
     setting the variable afterwards does not reach it until the next
     renewal (up to a year away), and clients that correctly pin the
     certificate meanwhile fail *hostname*
     verification against SANs that only say `localhost`. Boot warns when it
     sees this: either the configured hostnames are missing from the active
     certificate, or the certificate is loopback-only while the installation
     is served at a real host. To recover, supply
     `SECURE_INGRESS_CERTFILE`/`KEYFILE` (they always win), or deactivate the
     active `SSL.EndpointCertificate` row and restart to have a fresh one
     generated.

   A self-signed certificate works either way; clients pin it (curl:
   `--proxy-cacert`). The listener logs one loud error at boot if configured
   files are missing/unreadable, and a warning when the endpoint certificate
   expires within 30 days. Without a usable certificate the plain path still
   comes up — TLS connection attempts are refused and logged (on a first
   licensed boot, generation completes asynchronously moments later and TLS
   activates by itself).
3. The connecting tenant/user is authorized as usual (all existing auth and
   quota layers apply inside the tunnel).

Example (dev) — the common case needs no cert provisioning at all:

```bash
PRO=True iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
# then download the generated cert for pinning:
# curl -o rp-endpoint.pem http://localhost:4000/api/certificates/endpoint/download (logged in)
```

Bring-your-own certificate instead:

```bash
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout /tmp/rp_endpoint.key.pem -out /tmp/rp_endpoint.cert.pem \
  -subj "/CN=localhost"

PRO=True \
SECURE_INGRESS_CERTFILE=/tmp/rp_endpoint.cert.pem \
SECURE_INGRESS_KEYFILE=/tmp/rp_endpoint.key.pem \
iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
```

Rotating the generated identity: `ReactiveProxy.SSL.EndpointCertificateProvisioner.regenerate/1`
(remote console) — mints and activates a new certificate; pinned clients
must re-download. No UI/MCP surface yet. `:ssl` caches PEM files and refreshes
them on its own schedule (about two minutes), so the listener can keep
presenting the previous certificate for that long after `regenerate/1`
returns; `:ssl.clear_pem_cache/0` on the node makes it immediate. (Observed
2026-08-24 — the new row was active and the files rewritten while
`openssl s_client` still showed the old certificate.) Both `regenerate/1` and
a `SECURE_INGRESS_*` boot only mint/skip: a restart never replaces an
existing active row by itself.

### Sharing the front's certificate (Caddy / Let's Encrypt)

When a reverse proxy in front of the dashboard already holds a real
certificate for the installation's hostname, the secure ingress can serve
the same one — clients then need no pinning at all, and Caddy's renewals
flow through: the ingress re-validates the pair whenever the files' inode,
size or mtime changes, and `:ssl` re-reads them within its PEM-cache
refresh. Caddy rewrites the files in place on renewal, which that check
sees.

The docker-compose setup is wired for it. In `.env`:

```bash
SECURE_INGRESS_CERT_DIR=/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/<host>
SECURE_INGRESS_CERTFILE=/run/secrets/endpoint-tls/<host>.crt
SECURE_INGRESS_KEYFILE=/run/secrets/endpoint-tls/<host>.key
```

`docker-compose.yml` bind-mounts `SECURE_INGRESS_CERT_DIR` read-only at
`/run/secrets/endpoint-tls`; when it is unset the mount falls back to the
committed empty `priv/endpoint_tls_placeholder/` and does nothing. Never point
the fallback at a gitignored path — Docker creates a missing bind source as
`root`, which is how a default of `./priv/ssl/endpoint` locked the uid-1000 app
out of writing its own certificates. Caddy keeps that directory `0700 caddy:caddy`
and the key `0600`, so the container user (uid 1000, `deploy`) must be
granted read access — a POSIX ACL, with a default entry so renewed files
inherit it:

```bash
D=/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/<host>
sudo setfacl -m u:deploy:rx "$D"
sudo setfacl -d -m u:deploy:r "$D"
sudo setfacl -m u:deploy:r "$D"/<host>.crt "$D"/<host>.key
```

Then recreate the container (`docker compose up -d reactive_proxy_app` — a
plain restart does not apply a new mount). Boot logs
`TLS enabled on the proxy port (operator-provided endpoint certificate …)`;
`echo | openssl s_client -connect <host>:8888 -servername <host>` should show
the Let's Encrypt chain. The in-app generated row stays in the database,
unused, for as long as the env vars are set — they always win.

For the `testssl-ingress` conformance suite, set `TESTSSL_SCAN_HOSTNAME`
to the certificate's hostname (`.env`), otherwise its name checks grade the
runner's default `localhost`. With a CA-issued certificate the suite judges
the chain against public roots and expects revocation URIs — both green
with Let's Encrypt.

Caveats: this hands the front's private key to the app's user; Caddy's
`.crt` is a full chain (leaf + intermediates) and the key is EC, both of
which the ingress accepts; and `SECURE_INGRESS_HOSTNAMES` is irrelevant on
this path (it only shapes the *generated* certificate).

> **Rotation is per-node.** `regenerate/1` activates the new row in the shared
> database and writes the PEM files on **the node it ran on**. Other nodes keep
> presenting the certificate already on their own disk: the TLS accept path is
> deliberately database-free (a filesystem check per connection), and nothing
> re-materializes an activated row after boot. Nodes are not clustered — they
> share a database, not a PubSub mesh — so a broadcast would not reach them
> either. On a multi-node installation, run `regenerate/1` once and then
> restart the remaining nodes (each re-materializes the active row at boot),
> or provision the identity with `SECURE_INGRESS_CERTFILE`/`KEYFILE`, which is
> the supported path when several nodes must present the same certificate.
> A periodic per-node reconcile (compare the active row's fingerprint against
> the file on disk) is the obvious follow-up; it does not exist today.

## Plaintext policy

`SECURE_INGRESS_PLAINTEXT=deny` refuses every non-TLS connection on the proxy
port with a minimal 400 (logged and counted). Default `allow` keeps today's
behavior. The policy is boot-time; don't flip it on a shared dev server.

## Access certificates (client certificate auth)

A tenant registers **public client certificates** (no private keys), each
bound to one proxy user — the Access Certificates section of the Proxy
Users tab, the
`proxy-client-certificates` JSON:API routes, or the MCP tools
(`list/create/generate/delete/activate/deactivate_proxy_client_cert`).
Identity is pinned by the certificate's SHA-256 **fingerprint**, globally
unique across tenants; the issuer is irrelevant (self-signed is fine — the
listener requests a certificate without advertising CAs and never
chain-validates).

Two ways to get one:

- **Upload** (security-preferred): the client generates its own key + cert
  (`openssl req -x509 -newkey rsa:2048 -nodes ...`) and registers only the
  certificate PEM. The private key never leaves the client.
- **Generate**: the server mints an RSA-2048 key + self-signed certificate
  (`validity_days` 1–1095, default 365) and returns the private key
  **exactly once** — in the UI reveal modal, the MCP response's
  `private_key_pem`, or the JSON:API response's `meta.private_key_pem`. It
  is never stored; if lost, delete the registration and generate a new one.

  The reveal offers the identity as a **PEM** file (certificate + key) and,
  where the `openssl` binary is available, as a passphrase-protected
  **PKCS#12** (`.p12`) for Java, .NET, Windows and macOS keystores. Supply a
  passphrase in the generate form or let one be minted and shown beside the
  download. Both files are built during the reveal and cannot be produced
  afterwards, because nothing stores the key.

Certificate material is immutable — rotation is register-new + delete-old.

### Order of operations: certificates first

A certificate does **not** need a proxy user to exist. Register or generate
the certificates first, leaving them *unassigned*, then pick them from the
"Certificates for this user" list while creating the proxy user (or later,
from its edit modal). This avoids the deadlock the old model had, where a
certificate could not be created without a user and a user authenticating by
certificate was useless until one existed.

An unassigned certificate authenticates as nobody: the store refuses it with
`unassigned` in the logs, exactly like an unknown fingerprint. Unchecking a
certificate releases it for another user rather than deleting it, and
deleting a proxy user leaves its certificates behind, unassigned.

### How it interacts with the unified auth model

Each proxy user selects `auth_methods` ⊆ {Password, IP, Client Certificate}
combined by `auth_match` (**Any** = OR, **All** = AND):

- Registrations of users **without** the Client Certificate method are
  excluded from handshake matching — the cert is refused like an unknown
  one (`method_not_enabled` in logs).
- **Any**: a matched certificate authenticates the connection by itself
  (`auth_method: "cert"`); requests need no `Proxy-Authorization`, and a
  present header is not consulted for identity.
- **All**: the other selected methods are also owed. IP is checked at
  handshake (mismatch closes); Password is checked on the request head that
  opens the connection's traffic — credentials must resolve to the SAME
  proxy user or the answer is 407 and the connection closes. Recorded
  methods: `cert+basic`, `cert+ip`, `cert+basic+ip`.
- Selecting Client Certificate under **All** is the way to force mTLS for a
  user: they can then only connect over the TLS proxy leg.

An unmatched/deactivated/expired certificate, or one whose proxy user is
inactive, is **refused post-handshake** — never downgraded to anonymous.
Refusals are logged with the fingerprint (never the cert body), recorded to
the tenant's certificate-error surface when attributable, and counted in
telemetry.

### Propagation

Registration and proxy-user changes take effect immediately on the node
handling the write and within 30 s on other nodes (periodic reload). Open
connections are never terminated by registration changes — revocation
refuses NEW connections only.

## Client usage

```bash
# TLS to the proxy, certificate auth, no credentials:
curl -x https://proxy.example:8888 --proxy-cacert endpoint.cert.pem \
  --proxy-cert client.cert.pem --proxy-key client.key.pem \
  https://target.example/

# TLS to the proxy with ordinary credentials (no client cert needed):
curl -x https://proxy.example:8888 --proxy-cacert endpoint.cert.pem \
  --proxy-user 'user:password' https://target.example/
```

The TLS leg's ALPN offers `rpsr/1` (the companion relay's channel-auth
protocol, next section — only when `:secure_relay` is licensed) and
`http/1.1` — never h2. Ordinary clients negotiate HTTP/1.1 exactly as before.
The upstream scheme follows the **request**, not the socket: absolute-form
`http://` through the TLS leg dials the upstream with plain HTTP.

## Channel auth for the companion relay (rpsr/1)

> Requires the `:secure_relay` licence (see [Licensing](#licensing)). Without
> it the ingress never offers the `rpsr/1` token, and everything below is
> inert — the TLS leg itself keeps working.

The companion relay (`reactive-proxy-secure-relay`) authenticates its
connections on the **channel** rather than inside the relayed bytes. When
both sides support it, the TLS handshake negotiates ALPN `rpsr/1` and the
relay sends a small bounded preamble as the first bytes inside TLS — the
configured proxy-user credential plus the real client's IP/port — after
which the stream is verbatim forever. Wire contract:
`specs/030-relay-channel-auth/contracts/preamble_protocol.md`.

What this changes operationally:

- **Every inner protocol works behind the relay**, including h2c
  prior-knowledge and raw tunnels: a proxy user with
  `auth_methods: [client_cert, password]` and `auth_match: :all` is
  satisfied by the channel credential before the first relayed byte, so no
  per-request header is needed anywhere (HPACK made header injection
  impossible for h2c — that injection mechanism is deleted from the relay).
- **Password-only relays are supported.** A relay with no client
  certificate but a configured username/password authenticates the whole
  connection by the preamble credential — "install the relay, configure
  username/password, done". The named user's full policy still applies: a
  cert-requiring (`:all`) user is refused without the cert, and an `:ip`
  member is checked against the address the proxy OBSERVES.
- **Real client attribution.** On authenticated channels the relay-asserted
  `client-ip` becomes `inbound_connections.client_ip` and the rules/recording
  context IP — previously every relayed connection was attributed to the
  relay's own address (usually `127.0.0.1`). Attribution only: IP-based
  *authentication*, admission and rate limiting always use the observed TCP
  peer address, and an anonymous channel's asserted IP is ignored outright.
  Relayed connections are visible in the monitor as `alpn_protocol: rpsr/1`.
- **An explicit credential wins over an ambient IP match** on this path: the
  preamble credential selects the identity even when the relay's own address
  happens to be on some other user's IP allowlist, and an invalid credential
  refuses outright instead of silently falling back to that IP identity.
- **Failures are loud and rate-limited.** A malformed, oversized, or
  invalid-credential preamble logs a warning naming the failure class (never
  the credential), counts an auth failure against the relay's observed IP
  (the same limiter the 407 paths feed), and closes without writing a byte.
  A relay misconfigured with a wrong password will therefore block its own
  IP after enough attempts — the warn logs are what lead you to it.

Mixed versions need no coordination (contract §6): an old relay against a
new proxy keeps its former H1 header-injection behavior; a new relay against
an old proxy forwards verbatim with no credential and warns once per process
that password-requiring users will be refused.

## Recording

Every TLS-path connection yields one `inbound_connections` row with
`tls_to_proxy: true`, TLS version/cipher/ALPN and handshake duration, plus
`client_cert_fingerprint`, `proxy_user_id` and the cert `auth_method` when
certificate-authenticated. The monitor's connection details show a
"TLS to Proxy" badge and the client-cert fingerprint. Expiring access
certificates (<30 days) produce notifications linking to the Proxy Users
tab (Access Certificates section).

## HTTPS interception inside the TLS leg

A CONNECT arriving inside the TLS leg is intercepted under **exactly the same
conditions as on the plain port** — there is no separate switch for it. In
practice that means the tunnel is intercepted when the tenant has an active
CA and the target host is not in `ignored_hosts` (or, in `record_selected`
mode, is in `recorded_hosts`). The decrypted requests are then recorded,
matched against rules and mocks, and attributed to the connection's
`inbound_connections` row exactly like plain-leg HTTPS traffic.

Two things follow from that, and both matter operationally:

- **The client must trust your tenant CA**, exactly as on the plain port. A
  client that pins certificates, or has not installed the CA, will fail its
  inner handshake — and the proxy closes that tunnel rather than quietly
  relaying it onward. A silent downgrade to passthrough would hand an
  unverified origin a connection you asked to inspect, so it is not offered.
- **Where interception is not configured, the tunnel passes through blind**
  and only the connection is recorded, not the individual requests. Add the
  host to `ignored_hosts` when you want that deliberately — for pinned
  clients, for example.
- **The SSRF allowlist is applied where the plain port applies it.** A
  passed-through tunnel's CONNECT target is checked against
  `SSRF_CONNECT_ALLOWLIST` as part of the dial itself (both legs share
  `Connect.dial_passthrough/3`): 403 `Access denied`, an error-level `⛔` log
  line, and an `inbound_connections` row closed `ssrf_blocked`. An
  intercepted tunnel is not checked at CONNECT time: the target it finally
  dials is decided by the rules that run on the decrypted request —
  `rewrite_host` may retarget it — and *that* host is validated by the
  upstream dial. So a tenant fronting an internal name (say `mule.local`
  resolving to loopback) with rewrite rules works through the relay exactly
  as it does on the plain port, without allowlisting the pre-rewrite name.

  Two consequences for an **intercepting** tenant, both identical to the
  plain port: a probe at a private address is answered `200 Connection
  Established`, the inner TLS is terminated (minting a leaf for the name
  first), and only the request inside is refused — as a `502` whose body
  says `request blocked by SSRF protection`, a warning-level log line, and
  an `http_exchanges` row; the connection itself closes `normal`, so alerts
  keyed on `close_reason = ssrf_blocked` see only passthrough refusals. And
  because the leaf is minted before anything is dialed, an authenticated
  client can make the proxy generate one certificate per distinct
  never-resolving hostname; the tenant connection quota bounds how many at
  once, not how many over time.

Terminating the inner TLS requires a server-side handshake over an
`:sslsocket`, which OTP's `ssl` will not drive directly. It runs instead on a
custom `cb_info` transport (`SecureIngress.TlsInTls`) that lets the outer
socket stand in as the inner handshake's transport, so no loopback socket,
extra file descriptors or kernel buffering are involved per intercepted
tunnel.

## Capacity: concurrent handshakes

Admission control holds one **pending-handshake token** per connection, from
the moment it is accepted until its handshake completes, capped by
`max_pending_handshakes` (default 1000, override with
`REACTIVE_PROXY_MAX_PENDING_HANDSHAKES`). Connections arriving while the cap
is reached are closed immediately.

The original default of 500 was sized for the plain port, where a token is
held for microseconds. **On the TLS leg the token spans the entire TLS
handshake**, so 500 started governing at roughly a third of the client
concurrency the plain port tolerates; it was raised to 1000 on the strength of
the measurements below. Certificate authentication holds a token slightly
longer still — certificate verification, `peercert` read and fingerprint match
all happen before it is released — so an mTLS deployment reaches the ceiling
before a server-auth-only one does.

The symptom is distinctive: clients see a connection **closed immediately
after connecting** (`:closed` / `ECONNRESET`, not a timeout and not a 4xx),
and the proxy logs one line per refusal:

```
[ConnectionAdmission] Rejecting: handshake limit reached (500/500) client=...
```

That line is a warning, so it lands in `logs/debug.log`, not `logs/error.log`.
The live ceiling and current usage are readable at any time:

```elixir
ReactiveProxy.Proxy.ConnectionAdmission.stats()
#=> %{max_pending_handshakes: 1000, pending_handshakes: 0, total_rejected: 0, ...}
```

Measured on the mTLS leg at ~1000 concurrent connections, 10 requests each
(so every refused connection costs ten failed requests). "Cold" is the first
run after a restart:

| limit | state | refused | success | proxy req/s | avg response |
| --- | --- | --- | --- | --- | --- |
| 500 | cold | 500 | 50% | 1902 | — |
| 500 | warm | 216 | 78% | 3192 | 40.6ms |
| 1000 | cold | 0 | 100% | 2679 | 66.2ms |
| 1000 | warm | 0 | 100% | 3081 | 39.0ms |
| 2000 | cold | 0 | 100% | 2815 | 52.4ms |

Three things follow, and the second is easy to get backwards:

- **Size the limit to peak concurrent connection *establishment*, not to
  steady-state connections.** The scenario opens ~1000 connections at once, so
  a cap of 1000 admits all of them and 2000 buys nothing — the extra headroom
  is inert. Below that the ceiling bites abruptly rather than gradually: 100
  and 300 concurrent were clean at a limit of 500, 1000 concurrent was not.
- **Admitting everything is close to free here — compare goodput, not req/s.**
  A refusing configuration flatters its own rate, because req/s counts only
  the work it agreed to do. Warm at 500 completed 7,840 of 10,000 requests at
  3192 req/s; warm at 1000 completed all 10,000 at 3081 req/s and 39.0ms
  (against 40.6ms). Same per-request cost, 28% more work delivered. The
  apparent throughput "cost" of a higher limit in cold-start runs is a cache
  artifact, not the limit. None of this stays true at arbitrary concurrency:
  past the point where handshake CPU saturates, admitting more work must cost
  something, and this measurement does not reach that point.
- **A freshly restarted server is at its most fragile.** Cold auth, IP and
  certificate caches lengthen every handshake, so tokens are held longer and
  more of them overlap: at a limit of 500 the refusal rate doubled (216 → 500
  connections) purely from restarting, and even at 1000, where nothing is
  refused, average response time was 66.2ms cold against 39.0ms warm.

(Figures are single runs on one host with the load generator co-resident;
treat them as shape, not as capacity planning numbers for your hardware.)

## TLS 1.3 session resumption

The TLS leg issues **stateless TLS 1.3 session tickets**
(`stateless_with_cert`), on by default; disable with
`SECURE_INGRESS_SESSION_RESUMPTION=false`. A client that caches tickets (Go's
`tls.Config{ClientSessionCache: ...}`, OTP's `session_tickets: :auto |
:manual`) skips the key exchange **and the client-certificate signature** on
reconnects — the dominant per-connection CPU cost for high-churn mTLS clients
such as the companion tunnel.

Authentication is unaffected by design: the `_with_cert` ticket variant
restores the original leaf certificate into the resumed session, and the
ingress re-runs the fingerprint match against the registration store on
**every** connection, resumed or not. A deactivated access certificate is
therefore refused even by a client holding a still-valid ticket — tickets
never extend a revoked identity (covered by
`test/integration/secure_ingress_session_resumption_test.exs`). The
`auth_match: :all` extras (`:ip` at handshake, `:password` on the head
request) and connection recording (`tls_to_proxy`, ALPN, fingerprint) are
likewise identical on resumed connections.

Operational notes:

- Tickets live 2 hours by default (Erlang `ssl` app env
  `server_session_ticket_lifetime`); lifetime only bounds how long a client
  can skip the expensive handshake, never how long an identity stays valid.
- The ticket seed is random per listener start: after a restart, outstanding
  tickets stop resuming and clients transparently fall back to full
  handshakes. On multi-node installations each node's tickets are its own.
- Anti-replay is off: the ingress never enables 0-RTT early data, which is
  the only thing ticket replay could replay.
- OTP's public `:ssl.handshake/3` cannot issue tickets on an upgraded TCP
  socket (no ticket tracker), so the ingress replicates the upgrade with a
  per-listener tracker injected (`Proxy.SecureIngress.SessionTickets`, which
  documents the internals). If a future OTP changes those internals the
  ingress logs a throttled warning and falls back to full handshakes —
  resumption degrades, TLS does not.

## Limitations

- **No ALPN `h2` on the proxy leg.** The TLS leg does not advertise `h2`. An
  HTTP/2 connection preface sent over the TLS leg is still served (the relay's
  h2c clients rely on it); tunneled/absolute-form traffic to upstreams is
  unaffected.

## Validation

Manual runbook: `specs/029-secure-forward-proxy/quickstart.md`. Automated
end-to-end suite (live server): `./system_test/run_system_test.sh
system_test/secure_forward_proxy_test.exs` — it adapts to whether the live
server has an endpoint certificate configured (without one it verifies the
"TLS off, plain unchanged" contract). The plaintext-deny case lives in
integration tests only.
