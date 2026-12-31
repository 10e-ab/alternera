# HA Example — HAProxy + two proxy instances

A runnable, single-machine demonstration of the round-one production topology
(the decisions behind it are in the design record
`docs/design/MULTI_INSTANCE_DEPLOYMENT_PLAN.md`, "Production LB rollout"):
HAProxy load-balancing **two** alternera instances, with PROXY protocol
v1 on the proxy port and the two reverse proxy ports, and cookie-sticky HTTP (WebSocket-ready) for the web UI.

The database is deliberately **not** part of this stack: both instances
connect to the already-running dev Postgres container
(`alternera_postgres_18`) via the dev compose project's default
Docker network, which Compose names after the checkout's folder. Multi-instance safety against a shared DB is exactly what
PR #66 (instance identity + orphan sweeps) made safe.

```
                 ┌──────────────────────────────┐
  curl/browser ─▶│ HAProxy (alternera_ha_lb)           │
   :8888 proxy   │  :8888 tcp, send-proxy,      │
   :8443, :8080  │        leastconn             │
   reverse proxy │  :8443, :8080 the same       │
   :4000 UI      │                              │
   :8404 stats   │  :4000 http, cookie sticky   │
   :9999 API     │                              │
                 └───────┬──────────────┬───────┘
                         ▼              ▼
                  ┌───────────┐  ┌───────────┐
                  │ rp1       │  │ rp2       │   INSTANCE_ID=rp1 / rp2
                  │ 8888/4000 │  │ 8888/4000 │   prod release image
                  └─────┬─────┘  └─────┬─────┘
                        └──────┬───────┘
                               ▼
              alternera_postgres_18 (existing dev DB)
```

## Run it

Both instances share the native dev server's database, so they need the same
signing secrets it uses. Those are generated per checkout into
`.dev_secrets/` (see `config/runtime.exs`) and are not committed, so export
them first — compose fails fast if they are missing:

```bash
cd deploy/ha-example
export SECRET_KEY_BASE=$(cat ../../.dev_secrets/secret_key_base)
export TOKEN_SIGNING_SECRET=$(cat ../../.dev_secrets/token_signing_secret)
export RELEASE_COOKIE=$(openssl rand -hex 32)
docker compose build          # first build takes a while (full prod release)
docker compose up -d
docker compose logs -f rp1 rp2
```

If `.dev_secrets/` does not exist yet, start the dev server once (`mix
phx.server`) to create it.

- Web UI through the LB: http://localhost:4000 (dev credentials work — same DB)
- Proxy through the LB: `curl -x http://localhost:8888 https://example.com`
  (authenticate with a client from the dev DB: `curl -x http://USER:PASS@localhost:8888 ...`)
- A reverse site through the LB (a site served on `api.example.com`, with
  reverse proxy switched on for its tenant):
  `curl -k --resolve api.example.com:8443:127.0.0.1 https://api.example.com:8443/`
- HAProxy stats: http://localhost:8404/stats — watch which node takes traffic

Unlike `docker-compose.prod.yml`, which binds the web port to `127.0.0.1`,
these instances leave `WEB_BIND_ADDRESS` unset: inside a bridge network all
interfaces are the container's own, and HAProxy needs them. On separate hosts,
set `WEB_BIND_ADDRESS` to each host's private address and `WEB_TRUSTED_PROXIES`
to the balancer's, so that only the balancer can reach `:4000`.

⚠️ HAProxy publishes the **standard ports** (`8888`/`8443`/`8080`/`4000`) — stop the native
dev server first; the two cannot run at the same time.

## Things to try

**Failover** — kill a node mid-traffic:

```bash
docker stop alternera_ha_rp1      # SIGTERM → graceful drain (20s budget)
# stats page: rp1 goes DOWN after ~2 failed checks; traffic continues on rp2
docker start alternera_ha_rp1     # rp1 returns after 2 green checks
```

**Graceful drain** — `docker stop` sends SIGTERM. First the app marks itself
draining and holds for `ALTERNERA_SHUTDOWN_DRAIN_HOLD_SECONDS` (6s here)
with everything still serving, so HAProxy's `/up` check (inter 2s, fall 2)
sees a 503 and stops routing to it; then the multi-phase drain runs (close
listener → finish in-flight → H2 GOAWAY / WS Close → force-kill stragglers).
`stop_grace_period: 45s` keeps Docker's SIGKILL beyond hold + the 20s drain
budget + Phoenix's own drainers — the kill-grace rule from the plan doc. A
SIGKILL inside the hold would skip the drain entirely, so size this first.

**Preemptive drain** — to take a node out of rotation *without* stopping it
(watch connections fall, then SIGTERM):

```bash
docker exec alternera_ha_rp1 bin/alternera_server rpc \
  'Alternera.Proxy.HttpProxyServer.start_draining()'
# /up answers 503 reason "draining"; the node keeps serving. Undo:
docker exec alternera_ha_rp1 bin/alternera_server rpc \
  'Alternera.Proxy.HttpProxyServer.stop_draining()'
```

**Clustering** — both nodes hold the network alias `alternera-cluster`,
and `DNS_CLUSTER_QUERY` makes `DNSCluster` look it up every five seconds and
connect to `alternera_server@<ip>` (the release name) for each address.
`rel/env.sh.eex` names each node by the address that query returns, because a
node on two networks has two addresses and only that one is reachable from its
peers. Nothing else needs configuring: scaling up adds a node, and a restarted
node rejoins by itself.
A node whose own IPv4 address is not in the answer refuses to start, so it cannot
run unclustered unnoticed; `eval` and other one-off commands still run there.

```bash
docker exec alternera_ha_rp1 bin/alternera_server rpc 'IO.inspect(Node.list())'
```

Clustered, the monitor shows live traffic from every node, whichever one your
browser is on. Per-node figures (Metrics, Passthrough) stay per node.

**Stickiness** — sign in at :4000, note the `SERVERID` cookie; your LiveView
session stays on one node. Delete the cookie and reload a few times to hop.

**Stopping one node the production way (LB-first drain)** — instead of just
killing it, drain it at the LB so it stops receiving NEW connections while
existing tunnels ride on, then stop it once quiet:

```bash
# 1. Drain rp1 on both backends (one command per connection)
printf "set server proxy_nodes/rp1 state drain\n" | nc -w 2 localhost 9999
printf "set server ui_nodes/rp1 state drain\n"    | nc -w 2 localhost 9999
# stats page now shows rp1 as DRAIN; all new traffic goes to rp2

# 2. Wait for rp1's active sessions to bleed off (stats page / CSV), then:
docker stop alternera_ha_rp1        # SIGTERM → app's graceful drain handles stragglers

# 3. Bring it back — after restart, clear the drain state:
docker start alternera_ha_rp1
printf "set server proxy_nodes/rp1 state ready\n" | nc -w 2 localhost 9999
printf "set server ui_nodes/rp1 state ready\n"    | nc -w 2 localhost 9999
```

The drain state is HAProxy-side and **survives the backend's restart** — a
drained server stays drained until you set it `ready` again. The same actions
are available by ticking a server in the stats web UI (`stats admin` is
enabled — example-only, never expose that unauthenticated in production).
Caveat: on the UI backend, `drain` still admits clients whose `SERVERID`
cookie pins them to the draining node (that's what stickiness means); use
`state maint` to evict them immediately instead.

Both HAProxy configs health-check `GET /up` on the Phoenix port and accept
**status 200 only** — not `rstatus ^[23]`. A 3xx-tolerant check would read a
`force_ssl` redirect as healthy; `config/prod.exs` excludes `/up` from that
redirect for the same reason.

Two things to know about that check:

- **Both backends use it**, so a proxy-listener failure pulls the node out of
  the *web UI* backend too. On this single-container example the node is
  broken either way, but if you split the tiers, give the UI backend a
  UI-specific check.
- **A SIGTERM'd node answers 503 only during the pre-stop hold.** The flag
  is set by `Application.prep_stop/1`, which runs before the supervision tree
  comes down; once the tree starts stopping, `AlterneraWeb.Endpoint` goes
  first (children terminate in reverse order) and the node simply stops
  answering. So the hold is what makes the eviction graceful — with
  `ALTERNERA_SHUTDOWN_DRAIN_HOLD_SECONDS` unset (the default, 0) HAProxy
  still evicts the node, on refused connections rather than a clean 503.

## Deliberate limitations (this is a demo, not production)

| Limitation | Production answer (plan doc) |
|---|---|
| Nodes cluster on one Docker network | Same settings between VMs need a DNS name that returns every node, and open EPMD and distribution ports. Firewall them and use `-proto_dist inet_tls`: a cookie grants full control of a node, and relayed batches hold redacted customer traffic |
| Dev-only public secrets, shared dev DB | Real secrets per environment; managed/dedicated Postgres |
| Single machine, single HAProxy | 2–3 VMs, keepalived/VRRP HAProxy pair |
| `X-Forwarded-Proto: https` is a lie | HAProxy terminates real TLS for the UI |
| Per-tenant quotas/rate limits are per-instance | ≈2× configured values here — Phase 3 policy decision |

## Gotchas

- **Keep the instances' own ports closed to everyone but HAProxy.**
  `PROXY_PROTOCOL_ENABLED=true` (`:8888`) and
  `ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL=true` (`:8443`, `:8080`) make the
  listeners believe the client address in a PROXY header, whoever sends it. A
  connection without a header is served, under its own address.
- **Certificate/body storage is ephemeral** (inside the containers). Leaf
  certs are a cache and regenerate; recorded bodies above the disk threshold
  vanish on container recreation. Fine for a demo.
- The two instances heartbeat into `instance_registry` as `rp1`/`rp2`. After
  you tear the stack down, their rows go stale and the orphan sweeper (any
  live instance, e.g. the dev server) closes their leftover connection rows —
  that's the designed behavior, not a bug.
- Traffic recorded through this stack lands in the same dev DB you browse at
  the dev server's monitor — expect to see it there too.
