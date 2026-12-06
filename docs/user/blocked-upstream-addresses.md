---
title: Blocked upstream addresses
section: Basics
order: 7
summary: Why the proxy refuses to connect to loopback, private and metadata addresses, what a refusal looks like, and how the operator allows a host.
verified: "0.9.0"
---

The proxy refuses to connect to an address on its own host or on a
private network unless whoever runs the installation has allowed that
host. This page explains why, which addresses are covered, how a refusal
shows up, and how to allow a host.

## Why the proxy refuses these addresses

A proxy connects wherever it is asked to. Without a check, anyone who can
send a request through it can reach what the proxy's machine reaches and
they do not: a database or admin interface listening on loopback, a
service on the internal network, the cloud provider's metadata service
that hands out the machine's credentials. This class of attack is called
server-side request forgery (SSRF), and the check that stops it is the
SSRF guard.

The guard looks the target's name up once, checks every address the name
resolves to, and connects to the addresses it checked. A name that
resolves to a public address and a refused one is refused, and a second
lookup cannot swap in a different answer between the check and the
connection.

## Which addresses are refused

- Loopback: `127.0.0.0/8`, `::1`, and `0.0.0.0/8` and `::`, which the
  operating system routes to loopback.
- Private networks: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, the
  carrier-grade NAT range `100.64.0.0/10`, and IPv6 unique local
  addresses `fc00::/7`.
- Link-local addresses, `169.254.0.0/16` and `fe80::/10`, and the cloud
  metadata addresses `169.254.169.254` and `fd00:ec2::254`.
- Reserved, documentation, benchmarking, broadcast and multicast ranges.
- IPv6 forms that carry one of the IPv4 addresses above (IPv4-mapped,
  6to4, Teredo, NAT64).

A name that does not resolve at all is not a refusal: the exchange ends
as an unreachable upstream.

The guard applies to every connection the proxy opens for a client: a
forward-proxy request, an intercepted or blind `CONNECT` tunnel, a
WebSocket upgrade, a request a pipeline sent somewhere else, a reverse
site's upstream, [replaying](replay.md#replaying-an-exchange) straight to
the upstream, and extracting a certificate from a host on the
[certificates](certificates.md) page.

## What a refusal looks like

The client gets the same answer whichever host it asked for, and the
answer does not say which rule matched:

- A request through the proxy, or a WebSocket upgrade, answers `502` with
  "request blocked by SSRF protection" and the host and port it was
  going to.
- A blind `CONNECT` tunnel answers `403` "Access denied" and closes.
- Over HTTP/2, a request the proxy cannot answer with a `502` is reset.
- Replay and certificate extraction say "Destination not permitted".

The monitor's [**HTTP**](app:/monitor?monitor_tab=http) tab records the
exchange with the outcome **proxy refused** and the reason **refused
address** (see [the HTTP tab](recording.md#the-http-tab)). Its details
carry a note naming the host that would need allowing:

- A super admin's note also shows the current allowlist, entries as
  written, and how to add the host: on an installation licensed for
  `multi_user` the **Allowed addresses** page on Admin, which applies at
  once, then the `SSRF_CONNECT_ALLOWLIST` line and a restart as the
  alternative; otherwise only the line. The note names the
  [entry](#allowing-a-host) to add: the host alone when a reverse site's
  upstream was refused, `host@forward` for anything else, and for those
  also the entry that allows the refused port alone, such as
  `10.0.0.7:5432@forward`.
- A host counts as already allowed only when an entry allows it for the
  way this connection was made and for its port: a host listed alone, for
  reverse sites, is not allowed as a forward-proxy target.
- Everyone else's note says to ask whoever runs the installation.
- For a link-local or cloud metadata address written as an address, such
  as `169.254.169.254`, every reader's note says the proxy never connects
  there and no setting changes that.

A tunnel refused on the TLS front door also closes its connection on the
[**Connections**](app:/monitor?monitor_tab=connections) tab with the
reason **Ssrf blocked**, and the connection's details carry the same
note.

## Allowing a host

Whoever runs the installation lists the entries the guard lets through
in the `SSRF_CONNECT_ALLOWLIST` environment variable, separated by
commas, and restarts the proxy:

```sh
SSRF_CONNECT_ALLOWLIST=app.internal.example.com:8081,10.0.0.7:5432@forward,localhost@both
```

An entry is a host, optionally with a port, optionally followed by which
way the traffic flows:

| Entry | Allows |
| --- | --- |
| `mule.internal` | a reverse site's upstream, on any port |
| `mule.internal:8081` | a reverse site's upstream, on that port only |
| `10.0.0.7:5432@forward` | a forward-proxy or `CONNECT` target, on that port only |
| `localhost@both` | both, on any port |

A host alone answers for reverse sites, and for a tenant's AI assistant
base URL, which is checked the same way; `@reverse` says the same. The
proxy connects to IPv4 addresses only, so an entry for an IPv6 address
allows nothing. The two differ in who chooses the address: a reverse site's
upstream is typed once by a tenant admin, while a forward-proxy target
is chosen per request by every proxy user of every tenant. An entry with
`@forward` and no port therefore opens every port of that host to all of
them; name the port where one is enough. `@forward` also covers a
tunnel, a WebSocket upgrade, a request a pipeline sent somewhere else
(on a reverse site too), replay and certificate extraction.

On an installation licensed for `multi_user`, a super admin can also add
hosts without a restart on the Admin page's
[**Allowed addresses**](app:/admin?admin_tab=allowed_addresses) page. The page
applies them at once on every instance and lists the environment's
entries beside them; see
[allowed upstream addresses](admin-users-and-tenants.md#allowed-upstream-addresses).

An entry is compared with the host exactly as the request or the site
writes it, before any lookup: `app.internal.example.com` does not allow
`10.0.0.7`, even when the name resolves there. Case does not matter.
Development and test builds start with `localhost@both,127.0.0.1@both`;
a release starts with an empty list.

An allowed host is still looked up, whichever way the traffic flows, and
the proxy connects to the addresses it looked up. The host may resolve
to a loopback, private or reserved address, but a link-local or metadata
address is refused whether the host is allowed or not, and such an
address is refused as an entry: no entry can allow one. An allowed name
is otherwise trusted wherever it resolves when the proxy connects, after
a DNS change too, so allow only names whose DNS you control.
