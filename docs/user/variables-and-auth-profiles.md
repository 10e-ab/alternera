---
title: Variables and auth profiles
section: Traffic control
order: 12
summary: Named values substituted into tests at run time, and stored credentials attached to probe and replay requests by host.
verified: "0.1.0"
---

Both features live on the tenant page and are gated by licensing: the
**Variables** and **Authorization** tabs appear only when the
`variables` and `auth_profiles` features are enabled, and with the
features off the runtime substitutes nothing and attaches no token.

## Variables [pro]

A variable is a named value that tests read at run time, so one mock or
probe can serve several deployments without being edited. Write a
reference as `{{NAME}}`; a name is uppercase letters, digits and
underscores only, such as `{{BASE_URL}}` or `{{API_KEY_V2}}`.

### Where a reference is resolved

| Place                                   | Resolved                       |
|-----------------------------------------|--------------------------------|
| Mock and spy match-condition values     | Yes                            |
| Assertion values (mocks, spies, probes) | Yes                            |
| A probe's target URL, request headers and request body | Yes             |
| An auth profile's token URL, client ID, scope and username | Yes         |
| Mock response bodies and headers        | No — served as stored          |
| Routing rule transformations            | No — header values take `${…}` placeholders instead, see [writing rules](writing-rules.md#actions) |

An unresolvable reference is left as written, except in an auth
profile, where it is an error and no token request is sent.

### Global and environment variables

The tab has two lists. **Global Variables** apply everywhere.
**Environment Variables** belong to one environment — a named set such
as Development or Staging, created on the same tab with a **Name** and
**Description** — and override a global variable with the same key.
Both lists show **Key**, **Value**, **Description** and **Actions**.

A test picks its environment in the editor's **Environment** field;
**(Global variables only)** is the default. A probe run passes that
environment through, so environment-specific values and tokens apply.
Replay resolves against global variables only.

### Secrets

Tick **Secret (encrypted)** when adding a variable to store its value
encrypted. The list shows a masked value, the edit form's **Value**
field reads *leave empty to keep current*, and logs show the reference
rather than the value. The plaintext is decrypted only at the moment of
substitution.

Variables are cached in memory per tenant and the cache is dropped on
every create, update or delete, so a change applies to the next request.

## Auth profiles [pro]

An authorization profile binds a host pattern to credentials. When a
probe, or a replay with re-authorization on, targets a matching host,
the proxy fetches an access token, caches it, and writes it into the
request's `Authorization` header before sending. Existing header casing
is kept; if the request already carried an `Authorization` header only
its value is replaced, and duplicate copies are dropped.

The header is written by the proxy itself, so the client — a probe or
the replay modal — never sees the token. Proxied traffic from your own
clients is not touched: profiles apply only to requests the proxy
originates.

### The Authorization tab

**Authorization Profiles** lists each profile with its name, host
pattern, grant type, **Enabled**/**Disabled** badge and token status:
*no token*, *valid until …* with the expiry time, *expired*, or *last
fetch failed:* with the reason. The **Fetch token now** button acquires a token immediately
— use it to check a new profile — and the pause, pencil and trash
buttons disable, edit and delete. Creating and editing needs the
tenant-admin role.

### Profile fields

| Field                         | Notes                                                        |
|-------------------------------|--------------------------------------------------------------|
| **Name**                      | Display name                                                 |
| **Host Pattern**              | An exact hostname or `*.suffix` wildcard, stored lowercased  |
| **Grant Type**                | OAuth2 Client Credentials, OAuth2 Password, OAuth2 Refresh Token or Static Token |
| **Token URL**, **Client ID**, **Client Secret**, **Scope** | For the three OAuth2 grants; may contain `{{VARS}}` |
| **Client Auth Method**        | **Send in request body** or **Basic auth header**            |
| **Username**, **Password**    | OAuth2 Password only                                         |
| **Refresh Token**             | OAuth2 Refresh Token only                                    |
| **Static Token**, **Expires At** | Static Token only: a token you paste, with an optional manual expiry |
| **Authorization Header Prefix** | Written before the token; default `Bearer`                 |
| **Enabled**                   | Disabled profiles are never matched                          |

Secrets are stored encrypted and never shown again; the edit form shows
a placeholder and *leave blank to keep current*.

### Which profile applies

The enabled profile with an exact hostname wins over a wildcard; among
wildcards the longest suffix wins. A probe can opt out with its
`use_host_auth` flag, which is how a deliberate bad-credentials test is
written.

### Tokens

For the OAuth2 grants the token request is a form-encoded `POST` to the
**Token URL**; a static token needs no request. Tokens are kept in
memory per profile and environment:

- a token counts as valid until 30 seconds before its expiry; a response
  without `expires_in` is kept for 5 minutes, and a static token with no
  expiry never expires;
- concurrent requests for a stale token trigger one fetch;
- a failed fetch is remembered for 30 seconds and shown as the profile's
  status; **Fetch token now** bypasses that;
- editing, disabling or deleting a profile drops its tokens, and a
  restart clears them all.

Token requests go out through the proxy, attributed to the tenant, so
they are recorded like any other exchange. The form body of such a
request carries the client secret or password: add body
[masking patterns](recording.md#masking) such as `client_secret=[^&]*`
if you keep that traffic.

## Screenshots

![Variables](images/variables-light.png#gh-light-mode-only)
![Variables](images/variables-dark.png#gh-dark-mode-only)

![Auth profiles](images/auth-profiles-light.png#gh-light-mode-only)
![Auth profiles](images/auth-profiles-dark.png#gh-dark-mode-only)
