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
the **Host**. A host listed there was tunnelled without interception,
and its badge says why:

| What the tab shows | Cause | Fix |
|--------------------|-------|-----|
| **HTTPS**, reason **Normal**, tenant in **Record All** mode | The host or its domain is on the ignored list | **Stop Ignoring Host** / **Stop Ignoring Domain** in the row's **Actions** menu ([recording a passthrough host again](monitor-tabs.md#recording-a-passthrough-host-again)) |
| **HTTPS**, reason **Normal**, tenant in **Record Selected** mode | The host is not on the recorded list | **Record Host** / **Record Domain** in the same menu |
| **Fallback**, **Failure Reasons**: **No active ca** | The tenant has no active CA, so nothing can be intercepted; the tenant page shows "No active CA — HTTPS is 100% passthrough" | Activate a CA on the tenant's [**Certificates**](app:/tenants/{tenant}?tenants_tab=certificates) tab ([tenant CA](certificates.md#tenant-ca)) |
| **Fallback**, **Certificate generation failed** | The proxy could not mint a leaf certificate for the host | Look in the server log for the host; pre-generate it under [domain certificates](certificates.md#pre-generating-domain-certificates) to see the error |
| Reason **Rate Limited** | A recording rate limit was at its ceiling; traffic was forwarded but not recorded | Raise the limit on the gated [Rate Limiting](tenant-settings.md#rate-limits) card, or wait for the window to reset |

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
has a row with direction `client_handshake`, typically
`alert_unknown_ca`. The client does not trust the tenant's active CA:

1. Download the CA from
   [**Settings → SSL Certificates**](app:/settings?settings_tab=certificates).
2. Install it where that client looks — `--cacert` for `curl`, the
   system or browser store, a Java trust store, `NODE_EXTRA_CA_CERTS`
   and so on ([trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca)).
3. If it worked before and stopped, the active CA changed: a client has
   to trust the CA that is active now
   ([rotating the tenant CA](certificates.md#rotating-the-tenant-ca)).

A client that pins the upstream's real certificate can never accept an
intercepted one. Put such a host on the ignored list so it is tunnelled
untouched ([ignoring a host or domain](recording.md#ignoring-a-host-or-domain)).

## The proxy refuses the upstream's certificate

The request fails with an error from the proxy and the SSL Errors tab has a row with direction
`upstream` and a type such as `unknown_ca`, `self_signed`,
`hostname_mismatch` or `expired`. The proxy verifies the servers it
dials, by default against the operating system's CA bundle, which does
not know a private authority.

- For one internal host, expand the row and use **Skip Verification for
  Host**, **Import Certificate** or **Extract Cert from Host**
  ([fixing an upstream error from the row](monitor-tabs.md#fixing-an-upstream-error-from-the-row)).
- Before switching the tenant to **Verify with Custom CA
  Certificates**, read
  [when an upstream's certificate is not trusted](certificates.md#when-an-upstreams-certificate-is-not-trusted):
  that mode replaces the system bundle for every host.
- `expired` and `hostname_mismatch` are the upstream's problem; the skip
  list is the only way round them from here.
- An upstream that demands a client certificate fails differently, as
  `client_cert_required` or `client_cert_rejected`; see
  [upstream client certificates](certificates.md#upstream-client-certificates).
