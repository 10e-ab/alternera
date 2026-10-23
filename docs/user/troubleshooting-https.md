---
title: Troubleshooting HTTPS
section: Basics
order: 7
summary: Why an HTTPS host is not recorded, or fails, and where to fix each cause.
verified: "0.1.0"
---

An `https://` request through the proxy can go wrong in three ways: it
works but nothing is recorded, the client refuses the proxy's
certificate, or the proxy refuses the upstream's. Each leaves a trace on
a different monitor tab, so check them in this order.

## The request works but no exchange appears

Open the monitor's
[**Passthrough**](app:/monitor?monitor_tab=passthrough) tab and filter on
the **Host**. A host listed there was tunnelled without interception.
Its **Type** badge (**HTTPS**, **HTTP** or **Fallback**), the **Reason**
filter and the **HTTPS Fallback** card above the list say why:

| What the tab shows | Cause | Fix |
|--------------------|-------|-----|
| Type **HTTPS**, listed with the Reason filter on **Normal**, tenant in **Record All** mode | The host or its domain is in the passthrough hosts | **Record Host** in the row's **Actions** menu; when the host is passed through by a `*.domain` entry it asks first, since removing that entry records the domain's other hosts too ([recording a passthrough host again](monitor-tabs.md#recording-a-passthrough-host-again)) |
| Type **HTTPS**, Reason filter **Normal**, tenant in **Record Selected** mode | The host is not on the recorded list | **Record Host** / **Record Domain** in the same menu |
| Type **Fallback**; the HTTPS Fallback card's **Failure Reasons** lists **No active ca** | The tenant has no active CA, so nothing can be intercepted; the tenant page shows "No active CA — HTTPS is 100% passthrough" | Activate a CA on the tenant's [**Certificates**](app:/tenants/{tenant}?tenants_tab=certificates) tab ([tenant CA](certificates.md#tenant-ca)) |
| Type **Fallback**; **Failure Reasons** lists **Certificate generation failed** | The proxy could not mint a leaf certificate for the host | Look in the server log for the host; pre-generate it under [domain certificates](certificates.md#pre-generating-domain-certificates) to see the error |
| A probe, a token fetch for an auth profile or a replay through the proxy fails with `502` and "the tunnel to host:port cannot be intercepted" | The proxy's own requests are never tunnelled unread: with no active CA, or when the leaf cannot be minted, they are refused instead of falling back | Activate a CA as above; for a minting failure, look in the server log for the host |
| Listed with the Reason filter on **Rate Limited** | A recording rate limit was at its ceiling; traffic was forwarded but not recorded | Raise the limit on the gated [Rate Limiting](tenant-settings.md#rate-limits) card, or wait for the window to reset |

The menu entries change tenant settings and need the tenant admin role.
If the host is not on the Passthrough tab either, the request never
reached this tenant: check the client's proxy setting and which
[proxy user](members-and-proxy-users.md#proxy-users) — and so which
tenant — it authenticates as
([how the proxy knows the tenant](getting-started.md#how-the-proxy-knows-the-tenant)),
and look at the [**Connections**](app:/monitor?monitor_tab=connections)
tab for the client's address.

## The client refuses the proxy's certificate

The client reports an unknown issuer or a self-signed certificate in the
chain, and the [**SSL Errors**](app:/monitor?monitor_tab=ssl_errors) tab
has a row with direction **Client**, typically **Client: Unknown CA**
(`alert_unknown_ca`). Java clients and TLS 1.3 clients such as `curl`
reject the certificate without naming the cause, so their rows carry the
same type with a message that mentions `certificate_unknown` or
`bad_record_mac` ([SSL errors](monitor-tabs.md#ssl-errors)). Either way,
the client does not trust the tenant's active CA:

1. Download the CA from
   [**Settings → SSL Certificates**](app:/settings?settings_tab=certificates).
2. Install it where that client looks — `--cacert` for `curl`, the
   system or browser store, a Java trust store, `NODE_EXTRA_CA_CERTS`
   and so on ([trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca)).
3. If it worked before and stopped, the active CA changed: a client has
   to trust the CA that is active now
   ([rotating the tenant CA](certificates.md#rotating-the-tenant-ca)).

A client that pins the upstream's real certificate can never accept an
intercepted one. Add such a host to the passthrough hosts so it is tunnelled
untouched ([passing a host or domain through](recording.md#passing-a-host-or-domain-through)).

When the handshake inside the tunnel fails, the proxy closes the
connection; it does not fall back to tunnelling the host unread. The same
goes for a protocol that is not TLS or HTTP sent through `CONNECT` to an
intercepted host: it needs the host in the passthrough hosts.

## The proxy refuses the upstream's certificate

The request fails with an error from the proxy and the SSL Errors tab
has a row with direction **Upstream** and a type such as **Unknown CA**,
**Self-Signed**, **Hostname Mismatch** or **Expired**. The proxy verifies the servers it
dials, by default against the operating system's CA bundle, which does
not know a private authority.

- For one internal host, expand the row and use **Skip Verification for
  Host**
  ([fixing an upstream error from the row](monitor-tabs.md#fixing-an-upstream-error-from-the-row)).
  On a tenant in the default verification mode it is the only row
  action that fixes the host.
- **Import Certificate** and **Extract Cert from Host** save the
  certificate as an upstream CA, and that list is consulted only in
  **Verify with Custom CA Certificates** mode. Before switching the
  tenant to it, read
  [when an upstream's certificate is not trusted](certificates.md#when-an-upstreams-certificate-is-not-trusted):
  the mode replaces the system bundle for every host.
- **Expired** and **Hostname Mismatch** are the upstream's problem; the skip
  list is the only way round them from here.
- An upstream that demands a client certificate fails differently, as
  `client_cert_required` or `client_cert_rejected`; see
  [when an upstream rejects or demands a client certificate](certificates.md#when-an-upstream-rejects-or-demands-a-client-certificate).
