# Secure forward-proxy ingress: operator runbook

The forward-proxy port (8888 by default) accepts TLS connections alongside
plain ones, and a client can authenticate there with a registered client
certificate. This document is for whoever deploys and operates the server:
the endpoint certificate and its rotation, sharing a front proxy's
certificate, the plaintext policy, the companion relay, capacity and session
resumption.

Everything else lives in the two guides:

| Topic | Where |
| --- | --- |
| Configuring a client for TLS to the proxy, pinning the endpoint certificate, the `curl` flags | User guide, [TLS to the proxy](user/connecting-clients.md#tls-to-the-proxy) |
| Registering, generating, assigning and revoking access certificates | User guide, [Access certificates](user/members-and-clients.md#access-certificates) |
| How password, IP and certificate methods combine (**Any** / **All**) | User guide, [Authentication methods](user/members-and-clients.md#authentication-methods) |
| What is recorded for a TLS connection and where a refused certificate shows up | User guide, [Setting up certificate authentication end to end](user/connecting-clients.md#setting-up-certificate-authentication-end-to-end) |
| The handshake options, identity resolution, the relay preamble, classification inside the TLS leg, interception | Internals guide, `docs/internals/chapters/inbound-lifecycle.adoc`, "The TLS leg" and "CONNECT" |
| Endpoint certificate storage and renewal, the client-certificate store, session-ticket machinery | Internals guide, `docs/internals/chapters/tls.adoc` |
| Which licensing feature gates what | Internals guide, `docs/internals/chapters/tenancy-and-auth.adoc`, "Licensing"; [LICENSED_FEATURES.md](LICENSED_FEATURES.md) |

Two licensing facts an operator needs here: `secure_ingress` (TLS on the
port, the endpoint certificate, client-certificate authentication) is free
and on by default on every installation; `secure_relay` (the companion
relay's `rpsr/1` channel) is gated. Both are read from the boot snapshot, so
a licence change takes effect on restart.

## Enabling TLS on the proxy port

TLS is served when both hold:

1. The `secure_ingress` feature is on. It is by default; an operator can
   force it off with
   `config :alternera, :features, %{secure_ingress: false}`.
2. An **endpoint certificate** exists. Two sources, in priority order.

Without a usable certificate the plain path still comes up; TLS connection
attempts are closed before any handshake and the refusal is logged.

### Operator-provided certificate

| Env var | Meaning |
| --- | --- |
| `SECURE_INGRESS_CERTFILE` | PEM file with the endpoint certificate (a chain is allowed) |
| `SECURE_INGRESS_KEYFILE` | PEM file with its private key (unencrypted) |

When both are set they always win, and in-app generation is skipped
entirely. An empty value counts as unset. Setting only one of the two is a
misconfiguration: the server logs a warning naming the missing half, ignores
the half that is set and falls back to the generated certificate.

The listener re-validates the pair whenever either file's inode, size,
mtime, mode or owner changes, so a rotated file is picked up without a
restart (subject to the PEM-cache delay under
[Rotating the generated certificate](#rotating-the-generated-certificate)).
An operator-provided certificate is never renewed by the server, only
warned about when it is within 30 days of expiry: a log line at boot, and
while the node runs a system notification for super admins from the daily
certificate expiry check, which reads the configured file rather than the
generated certificate's database row.

```bash
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout /tmp/alternera_endpoint.key.pem -out /tmp/alternera_endpoint.cert.pem \
  -subj "/CN=localhost"

SECURE_INGRESS_CERTFILE=/tmp/alternera_endpoint.cert.pem \
SECURE_INGRESS_KEYFILE=/tmp/alternera_endpoint.key.pem \
./scripts/start_server.sh iex
```

### In-app generated certificate

With the two variables unset, a boot task generates a self-signed RSA-2048
certificate valid for 365 days, with the names from
`SECURE_INGRESS_HOSTNAMES` (comma-separated, `localhost` by default) as
SANs. It is stored installation-wide in the database with the private key
encrypted, and written to `endpoint/endpoint.pem` and
`endpoint/endpoint-key.pem` beside the CA certificate file (`priv/ssl/` by
default), the key with mode 0600. The task runs after the supervision tree
is up, so on a first boot TLS turns on by itself moments after the listener
logs that it has no endpoint certificate yet.

```bash
./scripts/start_server.sh iex
# then, signed in, download the generated certificate for pinning:
#   GET http://localhost:4000/api/certificates/endpoint/download
```

Clients pin the certificate (`curl --proxy-cacert`); see the user guide for
the client side.

**Renewal.** The generated certificate renews itself once it is within 30
days of expiry. Two things trigger that: the boot task, and the certificate
expiry check, which is scheduled every four hours with a twenty-hour
uniqueness window and so effectively runs once a day. Renewal reuses the
same keypair: public-key pins (`curl --pinnedpubkey`) keep working, while
clients that pin the certificate file must download the new PEM. The
renewal is announced with a warning-level log line saying exactly that. On
a multi-node installation the other nodes follow within thirty seconds; see
[Rotation is per node](#rotation-is-per-node).

**Set `SECURE_INGRESS_HOSTNAMES` before the first boot.** The certificate is
generated once and afterwards only reissued for expiry, so setting the
variable later does not reach it until the next renewal, up to a year away.
Meanwhile clients that pin the certificate correctly fail *hostname*
verification against SANs that only say `localhost`. Boot warns in two
cases: the configured hostnames are missing from the active certificate, or
the certificate covers only loopback names while the web host is a real
one. To recover, do one of:

- supply `SECURE_INGRESS_CERTFILE` and `SECURE_INGRESS_KEYFILE`;
- run `regenerate/1` (next section), which reads the hostnames configured
  now;
- deactivate the active `SSL.EndpointCertificate` row and restart, so the
  boot task generates a fresh one.

## Rotating the generated certificate

There is no UI or MCP surface for this; use a remote console.

```elixir
Alternera.SSL.EndpointCertificateProvisioner.regenerate()
```

`regenerate/1` mints a certificate with a **new keypair** and the currently
configured hostnames, activates it (the previous row stays in the database,
inactive) and rewrites the two files on the node it ran on. Every pinned
client must download the new certificate. A restart never replaces an
active, unexpired row by itself.

The listener hands `:ssl` the file paths, and `:ssl` reads them through its
PEM cache, which re-checks files every two minutes by default (OTP's
`ssl_pem_cache_clean`; the application does not change it). Every rewrite of
the generated pair therefore ends with `:ssl.clear_pem_cache()` on that
node, so the first handshake after `regenerate/1` returns presents the new
certificate. An operator-supplied pair replaced on disk gets no such call:
the listener can keep presenting the previous certificate for up to two
minutes, and `:ssl.clear_pem_cache()` from a remote console on the node
makes it immediate.

### Rotation is per node

Activation is a database write, but the certificate a node *serves* is
whatever is in its own `endpoint/` directory. The TLS accept path checks
only the filesystem, never the database, and nodes that are not clustered
share nothing else, so nothing can announce a rotation to them. Three
things write those files:

- activation, on the node where `regenerate/1` or a renewal ran. The
  renewal run by the expiry check is a single job for the whole
  installation, so it lands on one node;
- the boot task, when a file is missing or the pair on disk is not the
  active row's certificate and key;
- `SSL.EndpointCertificateReconciler`, which makes that same comparison on
  every node every thirty seconds.

So after a `regenerate/1` or an automatic renewal, run nothing else: for up
to thirty seconds the nodes present different certificates, then all of
them present the new one, with no restart. A node that cannot reach the
database, decrypt the key or write its files keeps presenting the
certificate it has and logs the failure on every pass.

The reconciler runs only where the generated certificate is in use (the
boot task's conditions: `SECURE_INGRESS_CERTFILE`/`KEYFILE` unset and
`:secure_ingress` licensed at boot). With the two variables set, each node
serves whatever its own files hold, and distributing and rotating them on
every node is the operator's job.

## Sharing the front's certificate (Caddy / Let's Encrypt)

When a reverse proxy in front of the dashboard already holds a CA-issued
certificate for the installation's hostname, the secure ingress can serve
the same one. Clients then need no pinning, and the front's renewals flow
through: the listener notices the changed files and `:ssl` re-reads them
within its PEM-cache interval.

`docker-compose.yml` is wired for it. In `.env`:

```bash
SECURE_INGRESS_CERT_DIR=/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/<host>
SECURE_INGRESS_CERTFILE=/run/secrets/endpoint-tls/<host>.crt
SECURE_INGRESS_KEYFILE=/run/secrets/endpoint-tls/<host>.key
```

The compose file bind-mounts `SECURE_INGRESS_CERT_DIR` read-only at
`/run/secrets/endpoint-tls`. When the variable is unset the mount falls back
to the committed, empty `priv/endpoint_tls_placeholder/` and does nothing.
Never point that fallback at a gitignored path: Docker creates a missing
bind source as `root`, and a default of `./priv/ssl/endpoint` would leave
`priv/ssl` root-owned on a fresh checkout, so the app could write neither
its endpoint certificate nor its CA.

Caddy keeps its certificate directory `0700` and the key `0600`, owned by
its own user, so the user the container runs as (`USER_UID` in
`docker-compose.yml`, 1000 by default) needs read access. A POSIX ACL
grants it:

```bash
D=/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/<host>
sudo setfacl -m u:<app-user>:rx "$D"
sudo setfacl -d -m u:<app-user>:r "$D"
sudo setfacl -m u:<app-user>:r "$D"/<host>.crt "$D"/<host>.key
```

The default entry does not carry the access over a renewal by itself. Caddy
writes a renewed file with mode `0600`, that mode becomes the new file's ACL
mask, and the inherited entry then grants nothing (`getfacl` shows
`user:<app-user>:r--  #effective:---`). The third command has to run again
after every renewal, and soon: the listener re-validates the pair when the
files change, so TLS on the proxy port is refused from the renewal until
the access is back (the log reads
`endpoint certificate unusable ({:certfile, :eacces})`). A systemd path
unit on the host runs it the moment Caddy replaces a file. The script
changes a file only when its entry is missing or masked, so its own change
does not start it again:

```sh
#!/bin/sh
# /usr/local/sbin/alternera-endpoint-cert-acl (mode 755)
set -eu
APP_USER=<app-user>
D=/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/<host>
for f in "$D/<host>.crt" "$D/<host>.key"; do
  [ -e "$f" ] || continue
  if getfacl -pc "$f" | grep "^user:$APP_USER:r" | grep -qv "#effective:-"; then
    continue
  fi
  setfacl -m "u:$APP_USER:r" "$f"
  echo "restored read access for $APP_USER on $f"
done
```

```ini
# /etc/systemd/system/alternera-endpoint-cert-acl.service
[Unit]
Description=Restore the Alternera app's read access to Caddy's renewed certificate

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/alternera-endpoint-cert-acl
```

```ini
# /etc/systemd/system/alternera-endpoint-cert-acl.path
[Unit]
Description=Watch Caddy's certificate folder for a renewed pair

[Path]
PathChanged=/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/<host>
Unit=alternera-endpoint-cert-acl.service

[Install]
WantedBy=multi-user.target
```

Enable it with `sudo systemctl daemon-reload` and
`sudo systemctl enable --now alternera-endpoint-cert-acl.path`. The
listener picks the readable pair up without a restart.

Then recreate the container (`docker compose up -d app`; a plain restart
does not apply a new mount). The boot log reads
`TLS enabled on the proxy port (operator-configured endpoint certificate, plaintext: allow)`,
and `echo | openssl s_client -connect <host>:8888 -servername <host>` shows
the CA-issued chain. A previously generated row stays in the database,
unused and no longer renewed, for as long as the variables are set. The
expiry check still reads that row, so a **Certificate Expiring**
notification for the endpoint certificate on such an installation is about
the unused generated certificate, not the files being served.

`docker-compose.prod.yml` takes a different route to the same end: it
mounts `./deploy/caddy.d` read-only at `/certs`, and the app reads key
files there through a supplementary group.

Things to know:

- This hands the front's private key to the app's user.
- A `.crt` holding the full chain (leaf plus intermediates) is fine: the
  first certificate in the file is the one checked against the key.
- `SECURE_INGRESS_HOSTNAMES` is irrelevant on this path; it only shapes the
  generated certificate.
- For the `testssl-ingress` conformance suite, set `TESTSSL_SCAN_HOSTNAME`
  to the certificate's hostname. The runner otherwise scans as `localhost`
  and the certificate-name checks grade that name instead of the
  listener's.

## Plaintext policy

`SECURE_INGRESS_PLAINTEXT` is `allow` (the default) or `deny`; any other
value stops the boot. Under `deny` every non-TLS connection on the proxy
port is refused, logged at warning level and counted
(`[:alternera, :secure_ingress, :plaintext_refused]`):

- a plain HTTP/1.1 connection is answered `400 Bad Request` with the body
  "Plaintext proxy connections are disabled on this endpoint. Use TLS.", so
  a person debugging a misconfigured client can see why;
- a cleartext HTTP/2 connection (prior knowledge) is closed without a
  reply.

The policy is read at boot.

## The companion relay

The companion relay authenticates on the channel instead of inside the
relayed bytes: the TLS handshake negotiates ALPN `rpsr/1`, and the relay's
first bytes inside TLS are a bounded preamble (at most 4096 bytes) carrying
a client credential and the real client's address. The mechanism is in
the internals guide, "The relay preamble". What it means in operation:

- **Without the `secure_relay` gate the relay is degraded, not broken.**
  The proxy then offers only `http/1.1`, and says so in one info line at
  boot. A relay that also offers `http/1.1` keeps relaying, with
  per-request `Proxy-Authorization` instead of a channel identity and with
  its connections attributed to the relay's own address. A client that
  offers only `rpsr/1` gets a `no_application_protocol` TLS alert.
- **A relay with a username and password but no client certificate
  works.** The preamble credential names the client and that user's
  whole policy is then enforced: a user that requires a certificate under
  **All** is refused without one, and an IP method is checked against the
  address the proxy observes, never the one the relay asserts.
- **An explicit credential wins over an ambient IP match.** The preamble
  credential selects the identity even when the relay's address is on some
  other user's IP list, and an invalid credential is refused outright
  instead of falling back to that IP identity.
- **Real client attribution.** On an authenticated channel the address the
  relay asserts becomes the connection's recorded client address and port
  (`inbound_connections.client_ip`, `client_port`) and the client IP the
  pipelines and recordings see. It is attribution only: IP authentication,
  admission and the failed-authentication limiter always use the observed
  peer address, and an anonymous channel's asserted address is ignored.
  Relayed connections are recorded with `rpsr/1` as their ALPN protocol.
- **A misconfigured relay can block its own address.** A malformed or
  oversized preamble, or an invalid credential, logs a warning naming the
  failure class (never the credential), counts as a failed authentication
  against the relay's observed address and closes the connection without
  writing a byte. After enough of them that address is blocked like any
  other, for every user behind the relay; the warnings are what lead you to
  it. Two faults are deliberately *not* counted, because they repeat on
  every connection and would block a healthy relay within seconds: a
  preamble with no credential for a user whose policy owes a password, and
  a user whose **All** policy selects a method the channel cannot evaluate.
  Both are logged, the first as a warning and the second as an error.

## HTTPS interception inside the TLS leg

A `CONNECT` arriving inside the TLS leg is intercepted under exactly the
same conditions as on the plain port; there is no separate switch. The
internals guide ("CONNECT", "Interception", "Passthrough") has the
mechanism. Operationally:

- The client must trust the tenant CA, exactly as on the plain port. When
  a client refuses the minted certificate, the TLS leg closes the tunnel
  instead of relaying it blind; put pinned hosts on the tenant's ignore
  list to tunnel them deliberately.
- A blind tunnel's target is checked against the SSRF allowlist's entries
  for the forward door, those ending in `@forward` or `@both`
  (`SSRF_CONNECT_ALLOWLIST`, plus the entries added on Admin → Allowed addresses while
  the `multi_user` gate is on) as part of the dial: `403` with the body
  `Access denied`, an error-level log line containing `SSRF protection
  blocked passthrough`, an exchange recorded with that `403` and the
  reason `refused_address`, and the connection row closed with the reason
  `ssrf_blocked` and the target it asked for. The same `CONNECT` on the
  plain port records the same exchange.
- An intercepted tunnel is not checked at `CONNECT` time, because a
  pipeline may still rewrite the host; the upstream dial validates the final target. A
  request to a blocked address is therefore answered `200 Connection
  Established`, has its inner TLS terminated, and is then refused with a
  `502` whose body ends in `request blocked by SSRF protection`, recorded
  as a failed exchange with the reason `refused_address`. It is logged at warning level only
  (`[H1Connection] SSRF block <host>:<port>`). The refused request ends
  the tunnel, and the connection row closes `error`, with that connection's
  request and byte counts, never `ssrf_blocked`: alerts keyed on that close
  reason or on error-level log lines see blind-tunnel refusals only.

## Capacity: concurrent handshakes

Admission control holds one pending-handshake token per accepted
connection, capped by `max_pending_handshakes` (default 1000, override
with `ALTERNERA_MAX_PENDING_HANDSHAKES`). A connection that arrives
while the cap is reached is closed immediately, unless the fair share
described below lets it reclaim a token.

The token is held from accept until the connection's first bytes have been
classified; it is released before the TLS handshake itself starts, which is
bounded separately at two seconds. The cap therefore governs how many
connections can be waiting for classification at once, and a burst of TLS
connections reaches it sooner than a plain burst of the same size: the
measurements below were taken on the certificate-authenticated TLS leg,
where a limit of 500 refused connections that the plain port admits. The
default was raised from 500 to 1000 on the strength of them.

The reverse-proxy TLS listener shares the same cap and differs: it holds its
token through its TLS handshake.

When the pool is full, admission shares it fairly between client addresses:
an address holding less than its fair share (the pool divided by the
addresses currently holding tokens) takes a token back from the address
holding the most, whose oldest pending connection is closed. Only a client
whose own address is already the biggest holder, or at its share, is refused
and closed immediately. A single address alone, such as a load generator on
one host, still gets the whole pool; an address that fills the pool with
silent connections cannot lock other clients out. Each reclaim logs a
`Handshake pool full: reclaimed ...` warning. Clients behind one NAT or load
balancer share their address's share, and so do all clients on the forward
port when PROXY protocol is enabled, because the token is taken before the
PROXY header is read. The protection is per address: a flood
from many addresses (an IPv6 /64 holds more than enough) still gets one share
each and can fill the pool.

The symptom is distinctive: clients see a connection **closed immediately
after connecting** (`:closed` / `ECONNRESET`, not a timeout and not a 4xx),
and the proxy logs one line per refusal:

```
[ConnectionAdmission] Rejecting: handshake limit reached (1000/1000) client=...
```

That line is a warning, so it is in `logs/alternera.log` and
`logs/debug.log`, not `logs/error.log`. The live ceiling and current usage
are readable at any time:

```elixir
Alternera.Proxy.ConnectionAdmission.stats()
#=> %{max_pending_handshakes: 1000, pending_handshakes: 0, total_rejected: 0,
#     total_reclaimed: 0, ...}
```

Measured on the certificate-authenticated TLS leg at about 1000 concurrent
connections, 10 requests each (so every refused connection costs ten failed
requests). "Cold" is the first run after a restart:

| limit | state | refused | success | proxy req/s | avg response |
| --- | --- | --- | --- | --- | --- |
| 500 | cold | 500 | 50% | 1902 | — |
| 500 | warm | 216 | 78% | 3192 | 40.6ms |
| 1000 | cold | 0 | 100% | 2679 | 66.2ms |
| 1000 | warm | 0 | 100% | 3081 | 39.0ms |
| 2000 | cold | 0 | 100% | 2815 | 52.4ms |

What follows from them:

- **Size the limit to peak concurrent connection *establishment*, not to
  steady-state connections.** The scenario opens about 1000 connections at
  once, so a cap of 1000 admits all of them and 2000 buys nothing. Below
  that the ceiling bites abruptly: 100 and 300 concurrent were clean at a
  limit of 500, 1000 concurrent was not.
- **Compare goodput, not req/s.** A refusing configuration flatters its own
  rate, because req/s counts only the work it agreed to do. Warm at 500
  completed 7,840 of 10,000 requests at 3192 req/s; warm at 1000 completed
  all 10,000 at 3081 req/s and 39.0ms (against 40.6ms). The measurement
  does not reach the concurrency where handshake CPU saturates, so it says
  nothing about limits far above 1000.
- **A freshly restarted server is at its most fragile.** At a limit of 500
  the refusals more than doubled (216 to 500 connections) purely from
  restarting, and at 1000, where nothing is refused, the average response
  time was 66.2ms cold against 39.0ms warm. The token is released before
  the handshake, so a slower handshake does not hold one longer; the likely
  mechanism, which these runs did not isolate, is that cold handshakes of
  connections already admitted delay classification of those still holding
  a token.

The figures are single runs on one host with the load generator
co-resident; treat them as shape, not as capacity planning numbers for your
hardware. The limit is enforced per node.

## TLS 1.3 session resumption

The TLS leg issues stateless TLS 1.3 session tickets that retain the client
certificate, on by default; disable with
`SECURE_INGRESS_SESSION_RESUMPTION=false` (any value other than `true` or
`false` stops the boot). A client that caches tickets skips the key
exchange and the client-certificate signature on reconnects, the dominant
per-connection CPU cost for high-churn certificate clients such as the
companion relay.

Authentication is unaffected: the fingerprint lookup runs on every
connection, resumed or not, so a deactivated access certificate is refused
even from a client holding a valid ticket. Why is in the internals guide,
`tls.adoc`, "Session resumption".

- Tickets live two hours, OTP's default (`ssl` application environment
  `server_session_ticket_lifetime`, which this application does not set).
  The lifetime bounds how long a client can skip the full handshake, never
  how long an identity stays valid.
- The ticket key is random per listener start. After a restart outstanding
  tickets stop resuming and clients fall back to full handshakes; on a
  multi-node installation a ticket resumes only on the node that issued it.
- One ticket is issued per handshake (`config :ssl,
  server_session_tickets_amount: 1`); a resumed handshake issues a fresh
  one.
- Anti-replay is off. The ingress never enables 0-RTT early data, which is
  the only thing a replayed ticket could replay.
- The ticket machinery relies on internal OTP `ssl` functions. If an OTP
  upgrade changes them, the ingress logs one warning and serves full
  handshakes until the listener next starts: resumption degrades, TLS does
  not.

## Verifying a deployment

`./system_test/run_system_test.sh system_test/secure_forward_proxy_test.exs`
runs the end-to-end suite against a live server. It adapts to whether that
server has an endpoint certificate: without one it checks that TLS is
refused and plain traffic is unchanged. The plaintext `deny` case is covered
by integration tests only.
