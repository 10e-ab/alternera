---
title: Replaying an exchange
section: Traffic control
order: 13
summary: Send a recorded request again, edited or as it was, through the proxy or straight to the upstream.
verified: "0.1.0"
---

## Replaying an exchange

Every HTTP exchange in the [monitor](recording.md#the-http-tab) and in
[search](search.md#simple-search) has an **Actions** menu with
**Replay**. WebSocket upgrades and CONNECT tunnels cannot be replayed
and do not offer it.

**Replay Request** opens with the recorded request on the left and an
empty response panel on the right.

### What you can edit

- The method and the URL.
- **Send via**: **Through proxy** (the default) or **Direct to
  upstream**.
- **Record this replay** — in proxy mode, whether the replay is stored
  as a new exchange.
- Query parameters, headers and the body, on three tabs. Each parameter
  and header row can be disabled or removed.
- When an [auth profile](variables-and-auth-profiles.md#auth-profiles)
  matches the host, the modal names it and offers **Re-authorize before
  sending (replaces recorded Authorization header)**, on by default; it
  fetches a token and writes it over the recorded credential.

Masked values stay masked: a header or query value the tenant masks is
shown as the mask token in a disabled field and the replay sends the
recorded value, which never leaves the server. A body that contains
maskable content, a binary body, or a body over 1 MiB is read-only and
sent as recorded; the modal says which. A compressed request body is
inflated for editing (up to 10 MiB) and compressed again to match the
`Content-Encoding` header actually being sent.

If the recorded request body was truncated by the tenant's body limit,
only the stored part can be replayed.

### What is sent

**Through proxy** loops the request back through the local proxy,
attributed to the exchange's tenant by a single-use internal token. It
is authenticated, processed by [rules](writing-rules.md#order-and-versions),
[mocks and spies](mocks.md#mock-responses), and recorded if the box is
ticked. The replay uses the original inbound protocol — HTTP/1.1 for an
HTTP/1.1 exchange, HTTP/2 for HTTP/2 — keeps header names in their
recorded casing and order, and keeps the recorded `Host` and
`User-Agent`. `Content-Length` is recomputed for the body you send;
`Transfer-Encoding`, `Connection`, `Proxy-Authorization` and the other
hop-by-hop headers are dropped.

**Direct to upstream** sends straight to the origin: no rules, mocks,
spies or recording. The connection is verified with the tenant's
[SSL verification](certificates.md#ssl-verification) settings and
refused for private or loopback targets.

### The result

**Send** turns into **Sending…**; a replay can run for up to two
minutes and can be cancelled. The response panel then shows the status,
the time taken, a note — *recorded as a new exchange*, *replayed
through the proxy — not recorded* or *sent directly to upstream — not
recorded* — and the response **Headers** and body with the same
masking and pretty-printing as an exchange view. A recorded replay
appears in the monitor as a new exchange.

## Screenshots

![Replay](images/replay-light.png#gh-light-mode-only)
![Replay](images/replay-dark.png#gh-dark-mode-only)
