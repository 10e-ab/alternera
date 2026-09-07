---
title: Certificates
section: Tenant administration
order: 32
summary: The tenant CA that lets the proxy read HTTPS, the certificates it trusts and presents upstream, and how it verifies servers.
verified: "0.1.0"
---

Four kinds of certificate belong to a tenant, on three tabs of the
tenant page. The **tenant CA** signs the certificates the proxy shows
to clients when it intercepts HTTPS. **Upstream CA certificates** are
the authorities the proxy trusts when it verifies servers. **Upstream
client certificates** are the identities the proxy presents to servers
that demand mutual TLS. The **SSL Verification** tab holds the
verification mode and the upstream CAs. A fifth kind, the access
certificate a client presents to the proxy, is covered under
[access certificates](members-and-proxy-users.md#access-certificates).

## Tenant CA

When a client opens a `CONNECT` tunnel, the proxy can only read the
request inside it by terminating TLS itself, with a certificate for
the target host that it mints on the fly. Those certificates are signed
by the tenant's active CA; a client that trusts the CA accepts them.
Every new tenant gets a generated **Default CA** at creation, already
active.

Without an active CA there is no error: HTTPS becomes a blind
passthrough. The tunnel is opened and the bytes flow, but nothing is
decrypted, recorded or matched against rules, and the passthrough is
counted on the monitor's [Passthrough tab](monitor-tabs.md#passthrough)
with the reason `no_active_ca`. The tenant page shows an amber banner on
every tab — "No active CA — HTTPS is 100% passthrough" — and the same
text is raised as a warning notification.

The **Certificates** tab lists the tenant's CAs under **SSL
Certificates** with **Name**, **Type** (**Generated** or **Uploaded**),
**Valid Until** and **Status**. Exactly one can be **Active**;
activating another deactivates the current one in the same
transaction. The row actions are **Details**, **Activate** or
**Deactivate**, **Download** (the public certificate as PEM in a
`.crt` file — the private key is never downloadable) and, on an
inactive CA only, **Delete**.

- **Generate New** takes a **Name**, the subject fields (organisation,
  country, state, city), **Validity (days)** — 3650 by default — and
  a **Key Size** of 2048 or 4096 bits. The common name becomes
  `<organisation> Root CA`.
- **Upload Existing** takes the CA certificate and, optionally, its
  private key, both PEM. Without the key the proxy cannot sign leaf
  certificates with it.

The private key is stored encrypted and only ever used to sign. Clients
trust the CA as described under
[trusting the tenant CA](connecting-clients.md#trusting-the-tenant-ca).

Under **Domain Certificates**, shown once the tenant has a CA, you can
pre-generate the leaf certificate for a host or a `*.example.com`
wildcard so that it is ready before the first request, and download a
single certificate or the whole bundle. Leaf certificates are otherwise
minted and cached on demand.

The MCP tools cover listing, activating, deactivating and deleting a CA
(`list_tenant_certificates`, `activate_tenant_certificate`, …);
generating or uploading one is done in the UI or through the JSON:API.

## Upstream CA certificates

When the proxy connects to an `https://` upstream it verifies the
server's certificate. With the default mode that means the operating
system's CA bundle, which does not know your private authorities. An
upstream CA certificate is a CA you add to the tenant's own trust list
so that servers signed by it verify cleanly.

They are managed under **Custom CA Certificates** on the **SSL
Verification** tab. **Upload CA Certificate** takes a **Name**, an
optional description and the **Certificate (PEM format)**. **Extract
from Host** connects to a **Hostname** and **Port** (443 by default),
fetches the certificate the server presents and shows it for review
before you add it — the quickest way to trust an internal server whose
CA file you do not have to hand. The table lists **Name**, **Subject**
and **Valid Until**, with **View Details**, **Download** and delete.

The list is used only in the **Verify with Custom CA Certificates**
mode below; it replaces the system bundle rather than extending it. A
certificate in the list may itself be a leaf: the proxy accepts it as
a trust anchor, the way a Java trust store does. Every certificate in
the list is trusted; there is no active flag. MCP:
`list_upstream_ca_certs`, `create_upstream_ca_cert`,
`delete_upstream_ca_cert`.

## Upstream client certificates

Some upstreams require the client to present a certificate. An
upstream client certificate is such an identity — leaf, optional
intermediate chain and private key — that the proxy presents when it
dials a host matching one of the identity's **Host Patterns**. The
**Client Certificates** tab lists them under **Upstream Client
Certificates** with **Name / Status**, **Subject** and key type, **Host
Patterns**, **Expires** with an expiry badge, and the fingerprint.

**Upload Certificate** takes the **Certificate (PEM)**, an optional
**Intermediate Chain (PEM, optional)**, the **Private Key (PEM)**, a
**Key Password** when the key is encrypted, and one host pattern per
line: an exact hostname or a single-level wildcard such as
`*.partner.example.com`, which matches `api.partner.example.com` but
not `a.b.partner.example.com`. The key is encrypted at rest on upload
and never shown again; the password is used once to decrypt it and not
stored. A PKCS#12 bundle must be converted to PEM first
(`openssl pkcs12 -in bundle.p12 -out bundle.pem -nodes`).

| Upload error                 | Meaning                                              |
|------------------------------|------------------------------------------------------|
| `key_mismatch`               | The key does not belong to the leaf certificate      |
| `password_required`, `wrong_password` | The key is encrypted and the password is missing or wrong |
| `unsupported_key_encryption` | scrypt-encrypted PKCS#8; re-encrypt with PBKDF2      |
| `certificate_expired`        | The leaf's validity has already ended                |
| `broken_chain`               | The chain does not link to the leaf                  |
| `invalid_host_pattern`       | Not a hostname or a single leading `*.` label        |

When several active identities match a host, an exact hostname beats a
wildcard and, at equal specificity, the newest wins; the proxy logs the
tie. A host with no matching identity is dialled without one. Certificate
material is immutable — rotate by uploading a new identity and deleting
the old — and **Deactivate** removes one from selection without
deleting it. Passing the expiry date does not deactivate an identity;
the upstream decides whether it still accepts it.

An upstream that rejects the identity fails the exchange as
`client_cert_rejected` with the host and fingerprint; it is not
retried, and the failure is recorded on the exchange in the monitor. An
upstream that demands a certificate when none matches fails fast as
`client_cert_required`. Details are in the operator document
`docs/UPSTREAM_MTLS.md`. MCP: `list_upstream_client_certs`,
`create_upstream_client_cert`, `activate_upstream_client_cert`,
`deactivate_upstream_client_cert`, `delete_upstream_client_cert`.

## SSL verification

**Certificate Verification Mode** on the **SSL Verification** tab
decides how the proxy checks the servers it connects to:

| Option                                        | Mode                     | Trust source                              |
|-----------------------------------------------|--------------------------|-------------------------------------------|
| **Verify with System CA Bundle (Recommended)** | `verify_peer`            | The operating system's CA bundle          |
| **Verify with Custom CA Certificates**        | `verify_peer_custom_ca`  | Only the tenant's upstream CA certificates |
| **No Verification (Insecure)**                | `verify_none`            | Any certificate is accepted               |

Both verifying modes check the hostname and walk chains up to four
certificates deep. **Skip Verification for Specific Hostnames** lists
hosts — one per line, wildcards such as `*.internal.example.com`
allowed — that are dialled without verification whatever the mode. A
matching upstream client certificate is still presented to a host on
the skip list. Use the skip list for a development host with a
self-signed certificate rather than switching the whole tenant to
**No Verification**.

A failed verification ends the exchange and is recorded on the monitor's
[SSL errors tab](monitor-tabs.md#ssl-errors). Each record carries the
host and port, the direction — `upstream` when the proxy was verifying
a server, `client_handshake` when a client's handshake with the proxy
failed — the error type and the certificate the server presented. The
upstream types are `unknown_ca`, `hostname_mismatch`, `expired`,
`not_yet_valid`, `self_signed`, `chain_invalid` and `revoked`; an
`unknown_ca` error from a private server is the cue to add its CA
under **Custom CA Certificates**, while a client-side `alert_unknown_ca`
means the client does not trust the tenant CA yet.

### Expiry notifications

A worker checks certificate expiry every four hours (with a once-a-day
uniqueness window) across the active tenant CA, every upstream CA,
active upstream client certificates, active access certificates and,
where the reverse proxy is licensed, server certificates. A certificate
that expires within 30 days raises a **Certificate Expiring** warning
notification, within 7 days an error, and past its date **Certificate
Expired**; each links to the tab that holds it. Renewing the
certificate resolves the notification. See
[notifications](notifications.md#tenant-notifications).

## Screenshots

![Tenant certificates](images/tenant-certificates-light.png#gh-light-mode-only)
![Tenant certificates](images/tenant-certificates-dark.png#gh-dark-mode-only)

![Upstream client certificates](images/upstream-client-certificates-light.png#gh-light-mode-only)
![Upstream client certificates](images/upstream-client-certificates-dark.png#gh-dark-mode-only)
