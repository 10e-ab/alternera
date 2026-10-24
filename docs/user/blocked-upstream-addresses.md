---
title: Blocked upstream addresses
section: Basics
order: 8
summary: Why the proxy refuses to connect to loopback, private and metadata addresses, what a refusal looks like, and how the operator allows a host.
verified: "0.1.0"
---

The proxy refuses to open a connection to an address on its own host or
on a private network unless whoever runs the installation has allowed
that host. This page explains why, which addresses that covers, how a
refusal shows up, and what allowing a host changes.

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
address** (see [the HTTP tab](recording.md#the-http-tab)), and the
exchange's details carry a note naming the host that would need
allowing. A super admin's note also shows the installation's current
allowlist and how to add the host to it: on an installation licensed for
`multi_user`, the **Allowed upstream addresses** card on Admin → System
first, which applies at once, and otherwise the
`SSRF_CONNECT_ALLOWLIST` line and a restart. Everyone else's note says to
ask whoever runs the installation. When the host is a link-local or cloud
metadata address written as an address, such as `169.254.169.254`, the
note says instead that the proxy never connects to one and that no
setting changes that, for every reader. A tunnel refused on the TLS front door
also closes its connection on the
[**Connections**](app:/monitor?monitor_tab=connections) tab with the
reason **Ssrf blocked**, and the connection's details carry the same
note.

## Allowing a host

Whoever runs the installation lists the hosts the guard lets through in
the `SSRF_CONNECT_ALLOWLIST` environment variable, separated by commas,
and restarts the proxy:

```sh
SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,app.internal.example.com
```

On an installation licensed for `multi_user`, a super admin can also add
hosts on the [**System**](app:/admin?admin_tab=system) tab of the Admin
Panel, under the **Allowed upstream addresses** card, without a restart:
the card applies them at once on every instance and lists the
environment's hosts beside them, as described under
[allowed upstream addresses](admin-users-and-tenants.md#allowed-upstream-addresses).

An entry is compared with the host exactly as the request or the site
writes it, before any lookup: `app.internal.example.com` does not allow
`10.0.0.7`, even when the name resolves there. Case does not matter:
`App.Internal.example.com` is the same name. Development and test builds start with
`localhost,127.0.0.1`; a release starts with an empty list.

What an entry allows depends on which way the traffic flows:

- A forward-proxy target, a tunnel, replay and certificate extraction
  connect to an allowed host by name without checking its addresses at
  all, so a name that resolves to a link-local or metadata address is
  connected to there: refusing those addresses as entries does not cover
  a name. Allow only names whose DNS you control.
- A reverse site's upstream is still looked up and checked. An allowed
  host may resolve to a loopback, private or reserved address, but a
  link-local or metadata address is refused whether the host is allowed
  or not: nothing a site fronts lives there.
