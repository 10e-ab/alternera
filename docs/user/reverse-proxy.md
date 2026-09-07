---
title: Reverse proxy
section: Tenant administration
order: 35
summary: Record inbound traffic by publishing a hostname that the proxy serves in front of an upstream.
verified: "0.1.0"
licensed: reverse_proxy
---

The forward proxy records what your clients send out. The reverse
proxy records what comes in: a **site** claims a public hostname, the
proxy answers for it on two shared listeners and forwards each request
to the site's upstream. Everything the forward path does — recording,
rules, mocks, WebSocket relay — applies, and the exchanges are marked
with direction `reverse`.

The listeners are installation-wide and off by default. They open only
when the operator sets `REVERSE_PROXY_ENABLED=true` (ports
`REVERSE_PROXY_TLS_PORT`, default 8443, and `REVERSE_PROXY_HTTP_PORT`,
default 8080) and the `reverse_proxy` feature is licensed at boot. Then
four gates decide whether a site is served — the installation flag,
licensing, the tenant's switch and the site's own switch — and a site
failing any of them is indistinguishable from one that never existed.

## Sites

The **Reverse Sites** tab starts with the tenant's **Reverse Proxy**
switch: **Enable Reverse Proxy** turns on `reverse_proxy_enabled`, the
third gate, and the tab shows **Using n of m sites** against the
tenant's `max_reverse_sites` (default 10). Enabling needs the feature;
disabling never does. Below it, **Reverse Sites** lists the sites with
**Name**, **Hostnames**, **Upstream**, **Certificate** and **Enabled**,
with actions to pause or resume, edit and delete.

**New Site** takes:

| Field                   | Meaning                                                              |
|-------------------------|----------------------------------------------------------------------|
| **Name**                | Display name                                                         |
| **Hostnames**           | One per line; see below                                              |
| **Upstream Scheme**, **Upstream Host**, **Upstream Port** | Where requests go, e.g. `https` / `app.internal.example.com` / `8443` |
| **Host Header Policy**  | **Preserve inbound Host header** (default) or **Rewrite Host to upstream host** |
| **Server Certificate**  | The certificate presented on the TLS listener; **None (plain HTTP only)** limits the site to port 8080 |
| **Forward headers**     | Inject `X-Forwarded-For`, `X-Forwarded-Proto` and `X-Forwarded-Host` (on by default) |
| **Enabled**             | The site's own switch                                                |

Rewriting sets the `Host` sent upstream to the upstream host, with the
port appended only when it is not the scheme's default. With forwarding
on, `X-Forwarded-For` gets the proxy's observed client address appended
to whatever the client sent, `X-Forwarded-Proto` says which listener
took the connection (`https` on 8443, `http` on 8080), and
`X-Forwarded-Host` carries the client's original `Host`. Recording
always attributes the exchange to the observed peer address, never to a
client-supplied header.

A change to a site is live on the node that made it before the save
returns and on the other nodes within 30 seconds.

```mermaid
sequenceDiagram
    participant C as Client
    participant P as Reverse listener
    participant U as Upstream
    C->>P: TLS ClientHello, SNI api.example.com
    Note over P: match SNI to a site, present its certificate
    C->>P: GET /v1/items, Host: api.example.com
    Note over P: Host must resolve to the same site (else 421)
    P->>U: GET /v1/items + X-Forwarded-*
    U-->>P: 200 OK
    P-->>C: 200 OK
    Note over P: exchange recorded, direction reverse
```

The listener answers a request it will not forward with a status
rather than a tunnel: `421 Misdirected Request` when the `Host` names
an unknown site or a different site than the SNI selected, or when the
request line names a foreign authority (the reverse listener is not an
open proxy); `405` for `CONNECT`; `400` for a missing or invalid
`Host`; `503` when the tenant's connection quota is full; `502` when
the upstream cannot be reached. On the TLS listener a ClientHello whose
SNI matches no served site, or a site with no certificate, gets the
handshake cancelled — no certificate is ever presented for a name the
proxy does not serve.

In the monitor's HTTP tab a **Direction** filter (**Outbound
(forward)** / **Inbound (reverse)**) appears whenever the installation
has the listeners enabled. The MCP tools are `list_reverse_sites`,
`get_reverse_site`, `create_reverse_site`, `update_reverse_site` and
`delete_reverse_site`, plus `update_tenant_reverse_proxy` for the
switch and the cap; the JSON:API routes live under
`/tenants/:tenant_id/reverse-sites`.

## Hostnames

A site claims one or more hostnames, entered one per line. A hostname
is normalised to lowercase without a trailing dot and must be a valid
DNS name; a single leading `*.` label makes it a wildcard, so
`*.acme.example.com` is allowed and `api.*.acme.example.com` is not.

Hostnames are claimed **globally**, across all tenants of the
installation: a second site — in any tenant — asking for a name that is
taken, or for a literal already covered by another site's wildcard, is
refused with `hostname_taken`. Editing a site replaces its whole
hostname set.

Matching prefers an exact hostname over a wildcard, and among wildcards
the longest suffix, so `*.acme.example.com` does not catch
`acme.example.com` itself. On the TLS listener the name comes from the
SNI and the `Host` header must agree with it; on the plain listener
only the `Host` header routes.

## Server certificates

A site on the TLS listener needs a certificate to present, chosen by
the site's **Server Certificate** field — there is no matching of SNI
against certificate names. The **Server Certificates** section below
the sites lists them with **Name / Source** (**Uploaded** or **Tenant
CA**), **Subjects** (the CN and SANs, as a hint for choosing), **Expires**
with a badge (**Expires in N days** under 30, **Expired** after) and the
fingerprint.

- **Upload Certificate** takes a **Name**, the **Certificate (PEM)**,
  an optional **Intermediate Chain (PEM, optional)** and the **Private
  Key (PEM)**. The key must match the leaf and the leaf must not have
  expired; the chain only has to parse. The key is encrypted at rest and
  never shown again.
- **Generate from tenant CA** mints a certificate signed by the
  tenant's active CA for the **Subjects (DNS names)** you list, valid
  for **Validity (days)** — 365 by default, capped at 398 and at the
  CA's remaining lifetime. Only clients that already trust the tenant
  CA accept it, which makes it a fit for internal consumers and test
  rigs, not for the public internet.

Certificate material is immutable and a certificate in use by a site
cannot be deleted: to rotate, upload the new one, point the site at it,
then delete the old. Passing the expiry does not stop serving; the badge
and an expiry notification are the warning. MCP:
`list_server_certificates`, `get_server_certificate`,
`upload_server_certificate`, `generate_server_certificate`,
`delete_server_certificate`; JSON:API under
`/tenants/:tenant_id/server-certificates`.

## Screenshots

![Reverse sites](images/reverse-sites-light.png#gh-light-mode-only)
![Reverse sites](images/reverse-sites-dark.png#gh-dark-mode-only)
