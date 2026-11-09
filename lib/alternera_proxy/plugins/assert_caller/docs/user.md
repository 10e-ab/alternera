---
title: Assert caller
section: Pipeline plugins
order: 21
summary: Pipeline plugin that tells the upstream who the signed-in caller is, in a short token the tenant signs.
verified: "0.1.0"
---

An **Assert caller** step tells the upstream who the caller is without
handing it the caller's own credential. It adds a short-lived token
(a JWT) that the tenant signs, naming the caller the request signed in
as, in an `Alternera-Caller` header. The upstream checks the token
against the tenant's published keys, and trusts what it says instead of
signing callers in itself. It needs the `client_auth` licence feature:
without it **Add step...** does not offer it, and a stored step is kept
but never applied (see
[Steps whose plugin is not available](pipelines.md#steps-whose-plugin-is-not-available)).
It stands in Before only. A pipeline on a reverse site that asks callers
to [sign in](reverse-proxy.md#asking-callers-to-sign-in):

```yaml
before:
  - plugin: assert_caller
    configuration:
      audience: orders-service
implementation:
  - plugin: continue
```

The settings:

- **Audience** (required): what the upstream calls itself. It becomes the
  token's `aud`, which the upstream checks, so a token meant for one
  service is refused by another.
- **Lifetime (seconds)**: how many seconds the token is valid, 5 to 3600; 60 when
  left empty. Keep it short: the upstream reads the token once, as the
  request arrives.
- **Header**: the header the token goes in, `Alternera-Caller` when left
  empty. A header the request needs as it is cannot be picked: its
  credentials and framing (`Authorization`, `Host`, `Content-Length`,
  `Cookie`, …), the hop-by-hop ones (`Connection`, `Upgrade`, …) and those
  the proxy writes itself (`Forwarded`, `X-Forwarded-*`). The field
  suggests the common request headers, less those.
- **Anonymous caller**: what a request with no signed-in caller gets.
  **Fail** (the default) fails the step with `unauthenticated` and
  `${error.status}` 401; **Skip** sends the request on without the
  header.

The token carries:

| Claim | Holds |
|---|---|
| `iss` | The tenant's issuer, `https://<proxy>/.well-known/alternera/<tenant id>` |
| `aud` | The step's audience |
| `sub` | The caller's proxy user id, or, for a token caller mapped to no proxy user, its token's subject |
| `auth_method` | How the caller signed in: `api_key`, `jwt`, `client_certificate`, or the forward door's method |
| `proxy_user_id` | The caller's proxy user, when it has one |
| `token_iss`, `token_sub` | For a caller that signed in with a token: its issuer and subject |
| `groups` | The caller's groups, when it has any |
| `scope` | The caller's scopes, space-separated, when it has any |
| `act` | For a call a pipeline made for the caller, who acts for it (see below) |
| `iat`, `nbf`, `exp`, `jti` | When it was made, from when and until when it is valid, and a random id |

`sub` alone does not tell a proxy user from a token caller: the subject
of a token caller mapped to no proxy user is whatever its issuer wrote,
and an issuer can write one that looks like a proxy user's id. An
upstream that grants by identity reads `proxy_user_id` for a proxy
user, and `token_iss` with `token_sub` for a token caller, never `sub`
on its own.

A pipeline's [Request](plugin-request.md) step calls a service as a proxy
user that **Pipelines may act as**, and the forward-side pipelines of that
service run on the call. An Assert caller step there names the caller the
call was made for, not that proxy user: `sub` and the claims above are
the original caller's, and `act` names the proxy user acting for it, as
`{"sub": "<proxy user id>"}`. When that call makes another, the second
call's user is `act` and the first's is nested inside it,
`{"sub": "<second>", "act": {"sub": "<first>"}}`, the way token exchange
(RFC 8693) writes a chain of actors. A call made for an anonymous caller
is the pipeline's own: `sub` is the proxy user and there is no `act`. The
forward-side pipelines' conditions, access settings and `${caller.…}`
variables see the proxy user the call is made as, which is whose
credentials they add.

The upstream fetches the public keys from
`https://<proxy>/.well-known/alternera/<tenant id>/jwks.json`, the
issuer followed by `/jwks.json`, which any JWT library takes as its key
set URL, and checks the signature (ES256), `iss`, `aud` and `exp`.
**Caller assertion keys**, on the [**Caller sign-in**](app:/tenants/{tenant}?tenants_tab=caller_sign_in)
page, shows the issuer and the key set URL to copy. The address is the
proxy's web address, so the upstream must be able to reach it.

The tenant's signing key is made the first time a step signs, and
**Rotate key** there makes a new one: the old key stops signing at once
on this node and within 30 seconds on the others, and stays in the key
set for a day, so an upstream that keeps the set for a while, or holds a
token signed just before, still accepts it. Rotate when you fear the key
is known to someone else; a lapsed licence does not stop you.

A header of the same name the client sent is removed, whether or not the
step adds its own, so a client cannot speak for someone else through
this step. A pipeline without the step passes such a header on as it
came; an upstream that checks the signature refuses it. The header the
step writes is added to the exchange's redacted headers, as a
[Configuration](pipelines.md#the-configuration-plugin) step's **Redact
headers** would, so the exchange records `[REDACTED]` in place of the
token. The editor's preview signs nothing: there the header reads
`(caller assertion for "<audience>")`.

A failure to read or make the tenant's key fails the step with
`assertion_failed`; the request is not sent without its header. The
step's **On failure**, a try or [On error](pipelines.md#on-error)
decides what the client gets.
