---
title: Certificates
section: Tenant administration
order: 32
summary: The tenant CA that lets the proxy read HTTPS, the certificates it trusts and presents upstream, and how it verifies servers.
verified: "0.9.0"
---

This page covers the certificates that let the proxy read HTTPS and talk
to upstreams, on the four pages of the
[tenant page](app:/tenants/{tenant})'s **Certificates** group:

- the tenant CA, which signs the certificates the proxy shows to
  clients when it intercepts HTTPS
  ([**Domain**](app:/tenants/{tenant}?tenants_tab=certificates));
- upstream CA certificates, the authorities the proxy trusts when it
  verifies servers, and the verification mode
  ([**Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification));
- upstream client certificates, the identities the proxy presents to
  servers that demand mutual TLS
  ([**Upstream identity**](app:/tenants/{tenant}?tenants_tab=client_certificates));
- the post-quantum key exchange policy, which decides whether a TLS
  connection may fall back to a classical key exchange
  ([**Key exchange**](app:/tenants/{tenant}?tenants_tab=key_exchange)).

The certificate a client presents to the proxy is covered under
[access certificates](members-and-clients.md#access-certificates),
and the reverse proxy's own under
[server certificates](reverse-proxy.md#server-certificates). None of
the four tabs is gated. Every write on them needs the `tenant_admin`
role, and an upstream client certificate can only be changed on the
tenant you are currently switched to: on another tenant's page the
controls render but the save fails with a toast.

## Tenant CA

When a client opens a `CONNECT` tunnel, the proxy can only read the
request inside it by terminating TLS itself, with a certificate for
the target host that it mints on the fly. Those certificates are signed
by the tenant's active CA; a client that trusts the CA accepts them.
Every new tenant gets a generated **Default CA** at creation, already
active, with the common name `<organisation> Proxy CA`, ten years of
validity and a 2048-bit key.

Without an active CA there is no error: HTTPS becomes a blind
passthrough. The tunnel is opened and the bytes flow, but nothing is
decrypted, recorded or matched against pipelines, and the passthrough is
counted on the monitor's [Passthrough tab](monitor-tabs.md#passthrough)
with the reason `no_active_ca`. The tenant page shows an amber banner on
every page — "No active CA — HTTPS is 100% passthrough" — and the same
text is raised as a **Security** warning notification. Deactivating,
switching or deleting a CA also drops the leaf certificates every node
has cached for the tenant, so a host the proxy was already intercepting
falls to passthrough, or is re-signed under the new CA, on its next
connection.

### Activating, downloading and deleting a CA

The [**Domain**](app:/tenants/{tenant}?tenants_tab=certificates)
section lists the tenant's CAs under **SSL
Certificates** with **Name** (and description), **Type** (**Generated**
or **Uploaded**), **Valid Until** and **Status**, newest first, ten per
page. Exactly one can be **Active**; activating another deactivates the
current one in the same transaction and writes the CA to disk on that
node. The row actions are **Details** (name, description, type,
organisation, common name, validity and status), **Activate** or
**Deactivate**, **Download** (the public certificate as PEM in
`<name>_ca.crt`, lower-cased with spaces as underscores — the private
key is never downloadable) and, on an inactive CA only, **Delete**,
which asks for confirmation and removes the CA together with every
domain certificate minted under it. An open **Details** window is kept
in the address as a `certificate` parameter, so reloading the page
keeps it open and **Back** closes it.

### Generating or uploading a CA

- **Generate New** takes a **Name**, **Organization**, **Country** (two
  letters), **State** and **City**, all required, **Validity (days)** —
  3650 by default — a **Key Size** of 2048 or 4096 bits, 4096 by
  default, and an optional **Description**. The common name becomes
  `<organisation> Root CA`. A new CA starts **Inactive**; activate it
  when the clients trust it.
- **Upload Existing** takes a **Name**, the CA certificate, optionally
  its private key, both PEM, and a description. Input that is not a
  certificate is refused as "Invalid certificate format", and a
  certificate that is not a CA (no `CA:TRUE` basic constraint) as not a
  CA certificate. Without
  the key the proxy cannot sign leaf certificates with it, so such a CA
  can be listed and downloaded but not activated: **Activate** answers
  "this CA was uploaded without its private key and cannot sign". A key
  has to be an RSA or EC key, the certificate's own, and without a
  passphrase: the proxy signs unattended and cannot be asked for one.
  Remove it first with
  `openssl pkey -in ca-key.pem -out ca-key-plain.pem`.

The private key is stored encrypted, with a key derived from the
installation secret and the tenant id, and only ever used to sign.
Clients trust the CA as described under
[trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca);
the [account page's](app:/settings?settings_tab=certificates) download
of the same certificate is named `<name>-CA.pem`.

### Rotating the tenant CA

Because a new CA starts inactive, a rotation need not interrupt HTTPS:

1. **Generate New** (or **Upload Existing** with its key). The current
   CA stays active.
2. **Download** the new CA and have every client trust it
   ([trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca))
   alongside the old one.
3. **Activate** the new CA. The old one is deactivated in the same
   step, the cached leaf certificates are dropped and each host is
   re-signed under the new CA on its next connection.
4. Watch the monitor's [SSL errors tab](monitor-tabs.md#ssl-errors) for
   a **Client: Unknown CA** row (`alert_unknown_ca`), which names a client that missed
   step 2.
5. When none appear, **Delete** the old CA; its domain certificates go
   with it.

### Pre-generating domain certificates

**Domain Certificates**, shown once the tenant has a CA, lets you
pre-generate the leaf certificate for a host so that it is ready before
the first request. Pick the CA (**(active)** marks the current one),
press **Generate Domain Cert** and enter a **Domain**. Leaf certificates
are minted per name on disk under that CA, and the proxy collapses
names: a host of exactly three labels such as `api.example.com` shares
one wildcard certificate with every sibling and is listed as
`*.example.com`; one- or two-label hosts and hosts of four labels or
more get their own. Names are lower-cased first, so `API.Example.com`
is the same certificate. Only certificates minted under the active CA are
used for traffic, so generate them there; the on-demand path caches the
same files. A CA keeps at most 5,000 leaf certificates: when a new one
takes it past that, the oldest are removed, and a removed one is minted
again the next time its host is requested. The table lists **Domain** and **Created** with a download
(`<domain>.pem`, with `wildcard` in place of `*`) and a delete per row,
and **Download Bundle** fetches every leaf under the chosen CA as one
`domain-certificates-<8 characters of the CA id>.pem`. That link is a
plain HTTP download, and it follows the tenant page you are on rather
than your default tenant; a tenant you are not a member of is refused
and sends you to your account's [Settings](app:/settings) page with the
reason.

The MCP tools cover listing, reading, activating, deactivating and
deleting a CA (`list_tenant_certificates`, `get_tenant_certificate`,
`activate_tenant_certificate`, `deactivate_tenant_certificate`,
`delete_tenant_certificate`); the JSON:API offers the same. Neither can
generate or upload one. Deleting the active CA is refused everywhere
with "deactivate the certificate before deleting it", and a delete
removes the CA's files on disk and clears its notification the same
way the page does.

Generating and uploading store the certificate's fingerprint, serial
number and subject alongside the key size and validity you chose;
`get_tenant_certificate` reports them.

## Upstream CA certificates

When the proxy connects to an `https://` upstream it verifies the
server's certificate. With the default mode that means the operating
system's CA bundle, which does not know your private authorities. An
upstream CA certificate is a CA you add to the tenant's own trust list
so that servers signed by it verify cleanly.

### Adding a CA by upload or from a host

They are managed under **Custom CA Certificates** on the
[**Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
section. **Upload CA Certificate** opens a panel with **Name**, an optional
description and the **Certificate (PEM format)**, a single certificate;
the upload is refused with "No certificate found in PEM data" or
"Invalid PEM format" otherwise. **Extract from Host** opens a panel
with a **Hostname** and **Port** (443 by default), connects with a
ten-second timeout, fetches the certificate the server presents — the
leaf, not its issuer — and shows it for review with the name prefilled
from the subject and the description "Extracted from host:port";
**Save Certificate** stores it. The connection leaves from the proxy's
own host, so it is held to the rule for upstream connections: a host
that resolves to a loopback, private or link-local address is answered
"Destination not permitted" unless whoever runs the installation has
allow-listed it (see
[Blocked upstream addresses](blocked-upstream-addresses.md#allowing-a-host)),
and so is the proxy's own
port. For the same reason it needs the `tenant_admin` role, the one
that saves the certificate: without it the panel is not offered, and
the monitor answers "You don't have permission to extract a certificate
from a host". The monitor's
[SSL errors tab](monitor-tabs.md#ssl-errors) offers the same two steps
per failed upstream from its own rows, and the
[HTTP](app:/monitor?monitor_tab=http) tab's **Extract cert from host**
action opens this panel with the exchange's host and port filled in.
The table lists
**Name**, **Subject** and **Valid Until**, newest first, ten per page,
with **View Details** (subject, issuer, validity, fingerprint, serial,
key type and size), **Download** (`<name>_ca.crt`) and delete; nothing
on a saved certificate can be edited. The open details window is kept in
the address the same way, as a `ca_certificate` parameter.

The list is used only in the **Verify with Custom CA Certificates**
mode below; it replaces the system bundle rather than extending it. A
certificate in the list may itself be a leaf: the proxy accepts it as
a trust anchor, the way a Java trust store does, which is why
extracting a server's own certificate is enough. A server's own
certificate is trusted for one host: the one it was extracted from or
imported for, which is stored with it, or a host its own names cover.
Presented by any other host it is refused, and it does not sign for
another host either: a certificate in the list is taken as an issuer
only when it is a CA (`CA:TRUE` in its basic constraints, and
certificate signing in its key usage where that is present), and a CA
stored with a host, such as an extracted self-signed certificate,
signs for that host alone. So the key of one internal server whose
certificate was extracted or imported cannot answer for the tenant's
other upstreams. A certificate uploaded as a file has no host stored with
it, so as a server's own certificate it works only where its names match;
and if it is a CA, as a self-signed server certificate often says it is,
it signs for every host, the way a private root does, and whoever holds
its key can answer for any of the tenant's upstreams. Extract a server's
own certificate from the host instead of uploading it, and upload only
real CAs. Every certificate in
the list is trusted; there is no active flag. MCP:
`list_upstream_ca_certs`, `create_upstream_ca_cert` (name, description
and the PEM; the subject, validity and fingerprint are derived from
it), `delete_upstream_ca_cert`.

## Upstream client certificates

Some upstreams require the client to present a certificate. An
upstream client certificate is such an identity — leaf, optional
intermediate chain and private key — that the proxy presents when it
dials a host matching one of the identity's **Host Patterns**. The
[**Upstream identity**](app:/tenants/{tenant}?tenants_tab=client_certificates)
section lists them under **Upstream
Client Certificates** with **Name / Status**, **Subject** and key type
(such as `RSA 2048`), **Host Patterns**, **Expires** with a badge
(**Valid**, **Expires in N days** under 30 days, **Expired**) and the
first 16 characters of the fingerprint with a copy button, oldest first,
ten per page.

### Uploading an identity for mutual TLS

**Upload Certificate** takes a **Name**, an optional description, the
**Certificate (PEM)**, an optional **Intermediate Chain (PEM,
optional)**, the **Private Key (PEM)** — plaintext, traditional
encrypted PEM or PKCS#8 with PBES2 (at most 1,000,000 PBKDF2
iterations) — a **Key Password** when the key is encrypted, and **Host Patterns**, one per line: an exact hostname or IP
address, or a wildcard such as `*.partner.example.com`, which matches
every host below `partner.example.com` at any depth
(`api.partner.example.com`, `a.b.partner.example.com`) but never
`partner.example.com` itself. Case does not matter, and a pattern takes
no port. The chain
is re-ordered leaf first whatever order it was pasted in. The key is
encrypted at rest on upload and never shown again; the password is used
once to decrypt it and not stored. A PKCS#12 bundle must be converted
to PEM first (`openssl pkcs12 -in bundle.p12 -out bundle.pem -nodes`).

The same upload over the [JSON:API](api.md) is
`POST /api/json/tenants/:tenant_id/upstream-client-certificates` with
the attributes `name`, `description`, `cert_pem`, `chain_pem`,
`key_pem`, `key_password` and `host_patterns`. A `key_password` sent
with a plaintext key is ignored, not refused. Nothing is stored unless
every check passes, and no read returns the key.

The upload is refused, with the reason shown in the dialog, when the
material fails one of the checks below. The JSON:API answers `422` with
the **Code** as the error's `code` and the same text as its `detail`:

| Refusal                                                                  | Code | Cause                                                       |
|--------------------------------------------------------------------------|------|-------------------------------------------------------------|
| "PEM-encoded certificate/key material is required; …"                    | `pem_required` | The material is not PEM (a PKCS#12 or DER file)   |
| "certificate, chain, or key material could not be parsed as PEM"         | `invalid_pem` | Unparseable, or not exactly one leaf certificate   |
| "the private key is password-protected; supply key_password"             | `password_required` | Encrypted key, no password                   |
| "the supplied key_password did not decrypt the private key"              | `wrong_password` | Wrong password                                  |
| "this key's encryption scheme is not supported; …"                       | `unsupported_key_encryption` | scrypt-encrypted PKCS#8; re-encrypt with `openssl pkcs8 -topk8 -v2 aes256 -in key.pem -out key-pbkdf2.pem` |
| "the provided key does not match the certificate's public key"           | `key_mismatch` | Key and leaf belong to different pairs            |
| "certificate has already expired"                                        | `certificate_expired` | The leaf's validity has ended              |
| "the certificate is not valid until <date> — upload it once it becomes valid" | `certificate_not_yet_valid` | The leaf's validity has not started; a stored identity is selectable at once, so one that is not valid yet would fail on the first request instead |
| "the chain certificates could not be linked into a single path from the leaf" | `broken_chain` | A chain certificate does not issue the one below it |
| "host_patterns must be non-empty; each entry must be an exact hostname or a \"*.example.com\" pattern (every host below example.com, at any depth), without a port" | `invalid_host_pattern` | No or malformed pattern, or one with a port |

### Which identity is used, deactivating and rotating

When several active identities match a host, an exact hostname beats a
wildcard, a longer wildcard beats a shorter one (`*.ingest.example.com`
beats `*.example.com` for `a.ingest.example.com`) and, at equal
specificity, the newest wins; the proxy logs the
tie and asks you to narrow the patterns. A host with no matching
identity is dialled without one. Certificate material is immutable —
rotate by uploading a new identity and deleting the old — and
**Deactivate** removes one from selection without deleting it. Name,
description and host patterns can be changed through the JSON:API
only; the page offers **Activate**, **Deactivate** and **Delete**,
which warns that "Upstreams requiring this identity will start
rejecting connections." Passing the expiry date does not deactivate an
identity; the upstream decides whether it still accepts it.

MCP: `list_upstream_client_certs`, `create_upstream_client_cert`,
`activate_upstream_client_cert`, `deactivate_upstream_client_cert`,
`delete_upstream_client_cert`.

### When an upstream rejects or demands a client certificate

An upstream that rejects the identity fails the exchange as
`client_cert_rejected` with the host and fingerprint; the exchange ends
as **Upstream aborted** with the reason `upstream_tls_error` in the
[monitor](app:/monitor). An upstream that demands a certificate when
none matches fails the same way as `client_cert_required`. Both are
written to the server log at warning level, from `[H1Connection]` for an
HTTP/1.1 upstream connection and `[H2Connector]` for an HTTP/2 one:

```
[H1Connection] upstream <host> rejected client certificate <fingerprint> during handshake (…)
[H1Connection] upstream <host> rejected client certificate <fingerprint> after handshake (…)
[H2Connector] upstream <host> rejected client certificate <fingerprint> during handshake (…)
[H2Connector] upstream <host> rejected client certificate <fingerprint> after handshake (…)
[H1Connection] upstream <host> demands a client certificate and none is configured for it (…) — upload an upstream client certificate with a matching host pattern
[H2Connector] upstream <host> demands a client certificate and none is configured for it (…) — upload an upstream client certificate with a matching host pattern
```

The **after handshake** form exists because a TLS 1.3 server reports a
refused client certificate only once the handshake has completed; the
proxy waits briefly for that alert on every new connection that carries
an identity, so the failure is attributed to the certificate instead of
surfacing as a connection reset on the first request.

- **The upload succeeded but the upstream still rejects it.** The proxy
  sends the leaf and the intermediates; the upstream has to trust the
  root they chain to. The fingerprint in the log line is the identity
  that was actually presented — compare it with the **Fingerprint
  (SHA-256)** column on the
  [**Upstream identity**](app:/tenants/{tenant}?tenants_tab=client_certificates)
  section.
- **No identity is presented** (`client_cert_required`). The host
  pattern has to match the hostname the proxy dials, which after a
  **Host Rewrite** [transformation](pipelines.md#the-rewrite-and-transform-plugins) is the rewritten host, not
  the one the client asked for; and the identity has to be active.
- **"the supplied key_password did not decrypt the private key" for a
  password you are sure of.** Re-encrypt the key with the `openssl
  pkcs8` command in the table above and upload that; a key protected
  with scrypt is refused whatever the password.
- **The same failure repeats on every request.** That is the intended
  behaviour: a rejected identity is not retried, so an upstream that
  has refused it is not hammered with the same certificate.

## SSL verification

**Certificate Verification Mode** on the
[**Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
section decides how the proxy checks the
servers it connects to. Choosing a radio saves at once; there is no
Save button:

| Option                                         | Mode                     | Trust source                              |
|------------------------------------------------|--------------------------|-------------------------------------------|
| **Verify with trusted roots (Recommended)**    | `verify_peer`            | The installation's [trusted roots](admin-users-and-tenants.md#trusted-roots), less those turned off for the tenant |
| **Verify with Custom CA Certificates**         | `verify_peer_custom_ca`  | Only the tenant's upstream CA certificates |
| **No Verification (Insecure)**                 | `verify_none`            | Any certificate is accepted               |

Both verifying modes check the hostname and walk chains up to four
certificates deep. The custom mode with an empty list trusts nothing,
so every `https://` upstream fails to verify until a CA is added; the
proxy logs a warning but the page shows nothing.

A change of the mode or of the skip list, and the deletion of a custom
CA, also applies to upstream connections the proxy already holds open:
they are retired, requests in flight finish on them, and the next request
dials again under the new rules.

### Trusted roots for a tenant

**Trusted roots for this tenant** lists the roots of the proxy host's
store (kept by a super admin under
[Trusted roots](admin-users-and-tenants.md#trusted-roots)), each with a
switch. Turning a root off here stops this tenant trusting it and leaves
every other tenant alone; a root the installation turned off shows as
**Turned off for every tenant** and cannot be switched back on here. A
root blocked for every tenant, or blocked for this tenant below, shows as
off with the reason, and is switched back on by unblocking it.
**Turned off** lists every root this tenant does not trust. The switches apply to **Verify with trusted roots**.

A root Mozilla removed from its root store is marked **Removed by
Mozilla**, and **Removed by Mozilla** lists them. While this tenant
still trusts one (and the installation has not kept it on purpose), a
red notice counts them, and a
[system notification](system-notifications.md) for the tenant names
them. **Review** opens **Removed by Mozilla** with them selected; **Turn
off for this tenant** stops this tenant trusting the selected ones. **When
Mozilla removes a root, for this tenant** chooses what happens: **As the
installation** follows the installation's setting (flag the root, or
turn it off for every tenant); **Turn it off** stops this tenant
trusting each removed root as Mozilla's list names it, with a warning
notification, and turns off the ones it trusts now. A root turned off
that way can be switched back on here; going back to **As the
installation** turns nothing back on.

**Blocked for this tenant** refuses a certificate wherever it appears
in this tenant's upstream chains: a root, an intermediate CA or a
server's own certificate, in both verifying modes, a custom CA
certificate included. Paste the certificate in PEM form or its SHA-256
fingerprint, with an optional name and reason; **Unblock** removes it.
The certificates the installation blocks for every tenant are listed
below, read-only.

Neither list applies where the proxy checks no upstream certificate: in
**No Verification**, for a host on the skip list, or in an HTTPS tunnel
(`CONNECT`) the proxy passes through without decrypting it, because the
tenant has no active [tenant CA](#tenant-ca).

A change applies at once, and connections the proxy already holds open
under the trust it takes away are retired as for a change of mode. Only
a tenant admin can change either list; other members see them read-only.
On an installation without the Admin page (the Free edition) a super
admin sees the installation's own list here instead.

A program reads and changes the same through the
[JSON:API](api.md#trusted-roots) under
`/tenants/:tenant_id/trusted-roots`, or the MCP tools
`get_tenant_trust`, `set_tenant_root_trusted`,
`set_tenant_trust_options`, `block_certificate_for_tenant` and
`unblock_certificate_for_tenant`, with the same roles.

### Skipping verification for specific hosts

**Skip Verification for Specific Hostnames** lists hosts — one per
line, saved with **Save Hostname Skip List** — that are dialled without
verification whatever the mode. An entry is an exact hostname or IP
address, or a wildcard such as `*.internal.example.com`, which matches
every host below `internal.example.com` at any depth
(`api.internal.example.com`, `a.b.internal.example.com`) but never
`internal.example.com` itself; list that host on its own line as well
when it needs skipping too. Case does not matter. Any other shape (`*`,
`api.*.com`, a host with a port) is saved but matches nothing. A matching upstream
client certificate is still presented to a host on the skip list. Use
the skip list for a development host with a self-signed certificate
rather than switching the whole tenant to **No Verification**.

### When an upstream's certificate is not trusted

An **Unknown CA** or **Self-Signed** error (`unknown_ca`,
`self_signed`) on the
[SSL errors tab](monitor-tabs.md#ssl-errors) for a private upstream has
two fixes. For one or a few hosts, add them to the skip list above and
leave the mode alone. To verify them properly, add their CA (or the
server's own certificate, with **Extract from Host**) under **Custom CA
Certificates** and switch to **Verify with Custom CA Certificates** —
but that mode *replaces* the trusted roots, so every public host the
tenant reaches then needs its CA in the list too. Do not switch modes
for the sake of a single internal host.

A failed verification ends the exchange and is recorded on the monitor's
[SSL errors tab](monitor-tabs.md#ssl-errors). Each record carries the
host and port, the direction — `upstream` when the proxy was verifying
a server, `client_handshake` when a client's handshake with the proxy
failed — the error type and the certificate the server presented. The
upstream types are `unknown_ca`, `hostname_mismatch`, `expired`,
`not_yet_valid`, `self_signed`, `chain_invalid` and `revoked`; an
`unknown_ca` error from a private server is the cue to add its CA
under **Custom CA Certificates**, while a client-side `alert_unknown_ca`
means the client does not trust the tenant CA yet, and
`proxy_client_cert_rejected` is the proxy refusing an
[access certificate](members-and-clients.md#access-certificates).

### Expiry notifications

The active tenant CA, every upstream CA, the active upstream client
certificates and the access and server certificates are checked for
expiry every four hours. One that expires
within 30 days raises a **Certificate Expiring** warning, within 7 days
an error, and past its date **Certificate Expired**, linking to the page
that holds it; the notification is resolved once the certificate is
replaced, deleted or deactivated. What is checked and how the
notification behaves is described under
[notifications](notifications.md#tenant-notifications).

## Post-quantum key exchange

A TLS connection agrees a key with a *key exchange*. A classical one
(X25519, P-256) could be broken by a future quantum computer, so traffic
recorded today could be read later; a hybrid one (X25519 plus ML-KEM,
`X25519MLKEM768`) stays safe. The proxy offers the hybrid first on every
connection already, and the [Quantum readiness](quantum-readiness.md)
page shows which hosts still end up classical. The
[**Key exchange**](app:/tenants/{tenant}?tenants_tab=key_exchange) section
decides what happens to those connections, for each side of the proxy:

- **Upstream connections**, the ones the proxy dials (forward and
  reverse traffic, pipeline calls, WebSockets).
- **Client connections**, the TLS clients open to the proxy: a reverse
  site's, and the forward proxy's own TLS toward a client whose HTTPS it
  reads (on the plain listener and inside the secure ingress). A site
  can [choose its own](reverse-proxy.md#client-key-exchange) instead;
  **Sites with their own setting** under the client side lists those
  sites, and a click opens one in its editor. The secure
  ingress's own outer TLS and a passthrough tunnel are not covered: the
  first is agreed before the proxy knows the tenant, and in the second the
  client's TLS is with the upstream, not with the proxy.

Each side is **Prefer post-quantum**, what the proxy has always done
(the hybrid when the other end can, classical when it cannot), or
**Require post-quantum**: only the hybrid groups and TLS 1.3. Require
starts in **Report only**: connections still go through, and one that
was not post-quantum is marked *would refuse* and listed under **Would
be refused** for the last 7 days, with the reason (the group the server
or client chose, or TLS 1.2). The same marks show as **Would refuse** on
the connection in the [Monitor](monitor-tabs.md#key-exchange) and on its
row in [Quantum readiness](quantum-readiness.md#the-list). Turn report-only off when that list is
empty or every host on it has an exception. Enforced, an upstream that
cannot use the hybrid is answered with 502 *the server refused a
handshake that offered only a post-quantum key exchange, which the
tenant's key exchange policy requires*, and a reverse-site client whose hello offers no hybrid group
is refused before any certificate is sent; the forward proxy's handshake
with such a client fails.

**Minimum TLS version** applies to both sides. At **TLS 1.3** an
upstream that speaks only TLS 1.2 is answered with 502 *the server cannot
use TLS 1.3*, and a TLS 1.2 client is refused.

### Exceptions by host

An exception names a host pattern (`legacy.example.com`, or
`*.example.com` for every host below example.com), a direction and a
reason, and replaces the side's setting for the hosts it matches, and a
site's own setting too. An
exact host wins over a wildcard, and a longer wildcard over a shorter one.

- **Allow classical**: Prefer for this host, exempt from Require.
- **Classical only**: never offer the hybrid. For a server or client
  that fails on the larger hello the hybrid needs. This is the only way
  to turn post-quantum off, and only for a host.
- **Require, enforced**: Require for this host even while the side is
  report-only, for hosts that must already be post-quantum.

**Add exception** on a row of **Would be refused** fills the new row in
for that host. Exceptions are saved as soon as they are added or
removed; the policy above is saved with the bar under it. A change
applies to new connections: the upstream connections the proxy keeps
open are closed and dialled again.
