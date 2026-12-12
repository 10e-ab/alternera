---
title: Pass client identity
section: Pipeline plugins
order: 21
summary: Pipeline plugin that tells the upstream who the signed-in client is, in a short token the tenant signs.
verified: "0.9.0"
---

An **Pass client identity** step tells the upstream who the client is without
handing it the client's own credential. It adds a short-lived token
(a JWT) that the tenant signs, naming the client the request signed in
as, in an `Alternera-Client` header. The upstream checks the token
against the tenant's published keys, and trusts what it says instead of
signing clients in itself. It stands in Before only. A pipeline on a reverse site that asks clients
to [sign in](reverse-proxy.md#asking-clients-to-sign-in):

```yaml
before:
  - plugin: pass_client_identity
    configuration:
      audience: orders-service
implementation:
  - type: continue
```

The settings:

- **Audience** (`audience`, required, at most 500 bytes): what the upstream calls itself. It becomes the
  token's `aud`, which the upstream checks, so a token meant for one
  service is refused by another.
- **Lifetime (seconds)** (`lifetime_seconds`): how many seconds the token is valid, 5 to 3600; 60 when
  left empty. Keep it short: the upstream reads the token once, as the
  request arrives.
- **Header** (`header`): the header the token goes in, `Alternera-Client` when left
  empty. A header the request needs as it is cannot be picked: its
  credentials and framing (`Authorization`, `Host`, `Content-Length`,
  `Cookie`, …), the hop-by-hop ones (`Connection`, `Upgrade`, …) and those
  the proxy writes itself (`Forwarded`, `X-Forwarded-*`). The field
  suggests the common request headers, less those.
- **Anonymous client** (`anonymous`): what a request with no signed-in
  client gets. **Fail** (`fail`, the default) fails the step with `unauthenticated` and
  `${error.status}` 401; **Skip** (`skip`) sends the request on without the
  header.

The token carries:

| Claim | Holds |
|---|---|
| `iss` | The tenant's issuer, `https://<proxy>/.well-known/alternera/<tenant id>` |
| `aud` | The step's audience |
| `sub` | The client's id, or, for a token subject mapped to no client, its token's subject |
| `auth_method` | How the client signed in: `api_key`, `jwt`, `client_certificate`, or the forward door's method |
| `client_id` | The client's id again, when the request signed in as a registered client |
| `token_iss`, `token_sub` | For a client that signed in with a token: its issuer and subject |
| `groups` | The client's groups, when it has any |
| `scope` | The client's scopes, space-separated, when it has any |
| `act` | For a call a pipeline made for the client, who acts for it (see below) |
| `iat`, `nbf`, `exp`, `jti` | When it was made, from when and until when it is valid, and a random id |

`sub` alone does not tell a registered client from an unmapped token subject: the subject
of one mapped to no client is whatever its issuer wrote,
and an issuer can write one that looks like a client's id. An
upstream that grants by identity reads `client_id` for a
client, and `token_iss` with `token_sub` for an unmapped token subject, never `sub`
on its own.

A pipeline's [Request](plugin-request.md) step calls a service as a
client that **Pipelines may act as**, and the forward-side pipelines of that
service run on the call. A Pass client identity step there names the client the
call was made for, not that client: `sub` and the claims above are
the original client's, and `act` names the client acting for it, as
`{"sub": "<client id>"}`. When that call makes another, the second
call's user is `act` and the first's is nested inside it,
`{"sub": "<second>", "act": {"sub": "<first>"}}`, the way token exchange
(RFC 8693) writes a chain of actors. A call made for an anonymous client
is the pipeline's own: `sub` is the client and there is no `act`. The
forward-side pipelines' conditions, access settings and `${client.…}`
variables see the client the call is made as, which is whose
credentials they add.

The upstream fetches the public keys from
`https://<proxy>/.well-known/alternera/<tenant id>/jwks.json`, the
issuer followed by `/jwks.json`, which any JWT library takes as its key
set URL, and checks the signature (ES256), `iss`, `aud` and `exp`.
**Signing keys**, on the [**Tokens**](app:/tenants/{tenant}?tenants_tab=tokens)
page, shows the issuer and the key set URL to copy. The address is the
proxy's web address, so the upstream must be able to reach it.

The tenant's signing key is made the first time a step signs, and
**Rotate key** there makes a new one: the old key stops signing at once
on this node and within 30 seconds on the others, and stays in the key
set for a day, so an upstream that keeps the set for a while, or holds a
token signed just before, still accepts it. Rotate when you fear the key
is known to someone else.

A header of the same name the client sent is removed, whether or not the
step adds its own, so a client cannot speak for someone else through
this step. A pipeline without the step passes such a header on as it
came; an upstream that checks the signature refuses it. The header the
step writes is added to the exchange's redacted headers, as a
[Configuration](pipelines.md#the-configuration-plugin) step's **Redact
headers** would, so the exchange records `[REDACTED]` in place of the
token. The editor's preview signs nothing: there the header reads
`(client identity token for "<audience>")`.

A failure to read or make the tenant's key fails the step with
`assertion_failed`; the request is not sent without its header. The
step's **On failure**, a try or [On error](pipelines.md#on-error)
decides what the client gets.
