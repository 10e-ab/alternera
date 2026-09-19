---
title: Certificates
section: Tenant administration
order: 32
summary: The tenant CA that lets the proxy read HTTPS, the certificates it trusts and presents upstream, and how it verifies servers.
verified: "0.1.0"
---

Four kinds of certificate belong to a tenant, on three tabs of the
[tenant page](app:/tenants/{tenant}). The **tenant CA** signs the
certificates the proxy shows to clients when it intercepts HTTPS.
**Upstream CA certificates** are the authorities the proxy trusts when
it verifies servers. **Upstream client certificates** are the
identities the proxy presents to servers that demand mutual TLS. The
[**SSL Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
tab holds the verification mode and the upstream CAs. A fifth kind, the
access certificate a client presents to the proxy, is covered under
[access certificates](members-and-proxy-users.md#access-certificates),
and the server certificates of the reverse proxy under
[server certificates](reverse-proxy.md#server-certificates). None of
the three tabs needs a licence. Every write on them needs the
`tenant_admin` role, and an upstream client certificate can only be
changed on the tenant you are currently switched to: on another
tenant's page the controls render but the save fails with a toast.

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
decrypted, recorded or matched against rules, and the passthrough is
counted on the monitor's [Passthrough tab](monitor-tabs.md#passthrough)
with the reason `no_active_ca`. The tenant page shows an amber banner on
every tab — "No active CA — HTTPS is 100% passthrough" — and the same
text is raised as a **Security** warning notification. Deactivating,
switching or deleting a CA also drops the leaf certificates every node
has cached for the tenant, so a host the proxy was already intercepting
falls to passthrough, or is re-signed under the new CA, on its next
connection.

### Activating, downloading and deleting a CA

The [**Certificates**](app:/tenants/{tenant}?tenants_tab=certificates)
tab (`?tenants_tab=certificates`) lists the tenant's CAs under **SSL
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
domain certificate minted under it.

### Generating or uploading a CA

- **Generate New** takes a **Name**, **Organization**, **Country** (two
  letters), **State** and **City**, all required, **Validity (days)** —
  3650 by default — a **Key Size** of 2048 or 4096 bits, 4096 by
  default, and an optional **Description**. The common name becomes
  `<organisation> Root CA`. A new CA starts **Inactive**; activate it
  when the clients trust it.
- **Upload Existing** takes a **Name**, the CA certificate, optionally
  its private key, both PEM, and a description. Input that is not a
  certificate is refused as "Invalid certificate format". Without the
  key the proxy cannot sign leaf certificates with it, so such a CA can
  be listed and downloaded but not activated: **Activate** answers
  "this CA was uploaded without its private key and cannot sign".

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
more get their own. Only certificates minted under the active CA are
used for traffic, so generate them there; the on-demand path caches the
same files. The table lists **Domain** and **Created** with a download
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
way the tab does.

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
[**SSL Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
tab. **Upload CA Certificate** opens a panel with **Name**, an optional
description and the **Certificate (PEM format)**, a single certificate;
the upload is refused with "No certificate found in PEM data" or
"Invalid PEM format" otherwise. **Extract from Host** opens a panel
with a **Hostname** and **Port** (443 by default), connects with a
ten-second timeout, fetches the certificate the server presents — the
leaf, not its issuer — and shows it for review with the name prefilled
from the subject and the description "Extracted from host:port";
**Save Certificate** stores it. The monitor's
[SSL errors tab](monitor-tabs.md#ssl-errors) offers the same two steps
per failed upstream from its own rows, and the
[HTTP](app:/monitor?monitor_tab=http) tab's **Extract cert from host**
action opens this panel with the exchange's host and port filled in.
The table lists
**Name**, **Subject** and **Valid Until**, newest first, ten per page,
with **View Details** (subject, issuer, validity, fingerprint, serial,
key type and size), **Download** (`<name>_ca.crt`) and delete; nothing
on a saved certificate can be edited.

The list is used only in the **Verify with Custom CA Certificates**
mode below; it replaces the system bundle rather than extending it. A
certificate in the list may itself be a leaf: the proxy accepts it as
a trust anchor, the way a Java trust store does, which is why
extracting a server's own certificate is enough. Every certificate in
the list is trusted; there is no active flag. MCP:
`list_upstream_ca_certs`, `create_upstream_ca_cert` (name, description
and the PEM; the subject, validity and fingerprint are derived from
it), `delete_upstream_ca_cert`.

## Upstream client certificates

Some upstreams require the client to present a certificate. An
upstream client certificate is such an identity — leaf, optional
intermediate chain and private key — that the proxy presents when it
dials a host matching one of the identity's **Host Patterns**. The
[**Client Certificates**](app:/tenants/{tenant}?tenants_tab=client_certificates)
tab (`?tenants_tab=client_certificates`) lists them under **Upstream
Client Certificates** with **Name / Status**, **Subject** and key type
(such as `RSA 2048`), **Host Patterns**, **Expires** with a badge
(**Valid**, **Expires in N days** under 30 days, **Expired**) and the
first 16 characters of the fingerprint with a copy button, oldest first,
ten per page.

### Uploading an identity for mutual TLS

**Upload Certificate** takes a **Name**, an optional description, the
**Certificate (PEM)**, an optional **Intermediate Chain (PEM,
optional)**, the **Private Key (PEM)** — plaintext, traditional
encrypted PEM or PKCS#8 with PBES2 — a **Key Password** when the key is
encrypted, and **Host Patterns**, one per line: an exact hostname or a
single-level wildcard such as `*.partner.example.com`, which matches
`api.partner.example.com` but not `a.b.partner.example.com`. The chain
is re-ordered leaf first whatever order it was pasted in. The key is
encrypted at rest on upload and never shown again; the password is used
once to decrypt it and not stored. A PKCS#12 bundle must be converted
to PEM first (`openssl pkcs12 -in bundle.p12 -out bundle.pem -nodes`).

The upload is refused, with the reason shown in the dialog, when:

| Refusal                                                                  | Cause                                                       |
|--------------------------------------------------------------------------|-------------------------------------------------------------|
| "PEM-encoded certificate/key material is required; …"                    | The material is not PEM (a PKCS#12 or DER file)             |
| "certificate, chain, or key material could not be parsed as PEM"         | Unparseable, or not exactly one leaf certificate            |
| "the private key is password-protected; supply key_password"             | Encrypted key, no password                                  |
| "the supplied key_password did not decrypt the private key"              | Wrong password                                              |
| "this key's encryption scheme is not supported; …"                       | scrypt-encrypted PKCS#8; re-encrypt with `openssl pkcs8 -topk8 -v2 aes256` |
| "the provided key does not match the certificate's public key"           | Key and leaf belong to different pairs                      |
| "certificate has already expired"                                        | The leaf's validity has ended                               |
| "the certificate is not valid until <date> — upload it once it becomes valid" | The leaf's validity has not started                    |
| "the chain certificates could not be linked into a single path from the leaf" | A chain certificate does not issue the one below it     |
| "host_patterns must be non-empty; each entry must be an exact hostname or a single-level \"*.example.com\" wildcard" | No or malformed pattern |

### Which identity is used, deactivating and rotating

When several active identities match a host, an exact hostname beats a
wildcard and, at equal specificity, the newest wins; the proxy logs the
tie and asks you to narrow the patterns. A host with no matching
identity is dialled without one. Certificate material is immutable —
rotate by uploading a new identity and deleting the old — and
**Deactivate** removes one from selection without deleting it. Name,
description and host patterns can be changed through the JSON:API
only; the tab offers **Activate**, **Deactivate** and **Delete**,
which warns that "Upstreams requiring this identity will start
rejecting connections." Passing the expiry date does not deactivate an
identity; the upstream decides whether it still accepts it.

An upstream that rejects the identity fails the exchange as
`client_cert_rejected` with the host and fingerprint; it is not
retried, and the exchange ends as **Upstream aborted** with the reason
`upstream_tls_error` in the [monitor](app:/monitor). An upstream that
demands a certificate when none matches fails the same way as
`client_cert_required`, and the log names the host and the missing
pattern. Details are in the operator document `docs/UPSTREAM_MTLS.md`.
MCP: `list_upstream_client_certs`, `create_upstream_client_cert`,
`activate_upstream_client_cert`, `deactivate_upstream_client_cert`,
`delete_upstream_client_cert`.

## SSL verification

**Certificate Verification Mode** on the
[**SSL Verification**](app:/tenants/{tenant}?tenants_tab=ssl_verification)
tab (`?tenants_tab=ssl_verification`) decides how the proxy checks the
servers it connects to. Choosing a radio saves at once; there is no
Save button:

| Option                                         | Mode                     | Trust source                              |
|------------------------------------------------|--------------------------|-------------------------------------------|
| **Verify with System CA Bundle (Recommended)** | `verify_peer`            | The operating system's CA bundle          |
| **Verify with Custom CA Certificates**         | `verify_peer_custom_ca`  | Only the tenant's upstream CA certificates |
| **No Verification (Insecure)**                 | `verify_none`            | Any certificate is accepted               |

Both verifying modes check the hostname and walk chains up to four
certificates deep. The custom mode with an empty list trusts nothing,
so every `https://` upstream fails to verify until a CA is added; the
proxy logs a warning but the tab shows nothing.

### Skipping verification for specific hosts

**Skip Verification for Specific Hostnames** lists hosts — one per
line, saved with **Save Hostname Skip List**, wildcards such as
`*.internal.example.com` allowed and matching exactly one label — that
are dialled without verification whatever the mode. A matching upstream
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
but that mode *replaces* the system bundle, so every public host the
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
[access certificate](members-and-proxy-users.md#access-certificates).

### Expiry notifications

A worker checks certificate expiry every four hours, with a
twenty-hour uniqueness window so that the extra runs only fill in for
a failed one, across the active tenant CA, every upstream CA, active
upstream client certificates, active access certificates and, with the
`reverse_proxy` feature, server certificates. A certificate that
expires within 30 days raises a **Certificate Expiring** warning
notification, within 7 days an error, and past its date **Certificate
Expired**; each names the certificate type and links to the tab that
holds it. The notification stays until the certificate is no longer
in that state — replaced, deleted or deactivated — and is then
resolved by the next run, acknowledged or not. See
[notifications](notifications.md#tenant-notifications).
