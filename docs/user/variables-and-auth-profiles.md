---
title: Variables and auth profiles
section: Traffic control
order: 12
summary: Named values substituted into tests at run time, and stored credentials attached by host to replayed requests and to pipeline calls and traffic.
verified: "0.1.0"
licensed: variables
---

Both features live on the [tenant page](app:/tenants/{tenant}) and are
gated by licensing: the
[**Variables**](app:/tenants/{tenant}?tenants_tab=variables) and
[**Authorization**](app:/tenants/{tenant}?tenants_tab=authorization)
tabs (`?tenants_tab=variables` and `?tenants_tab=authorization`) appear
only when the `variables` and `auth_profiles` features are enabled, and
with the features off no token is attached. Variables already stored
keep being substituted, since the runtime reads them as the system.
After a licence lapse the tabs are gone even while rows remain; the
rows are kept and come back with the licence. The
tenant page itself opens for tenant admins and for super admins with
the `super_admin_bypass` gate; see
[the tenant page](tenant-settings.md#the-tenant-page).

## Variables

A variable is a named value that tests read at run time, so one mock or
spy can serve several deployments without being edited. Write a
reference as `{{NAME}}`; a name is uppercase letters, digits and
underscores only, such as `{{BASE_URL}}` or `{{API_KEY_V2}}`. Anything
else between double braces is not a reference and is left alone.

### Where a reference is resolved

| Place                                   | Resolved                       |
|-----------------------------------------|--------------------------------|
| Mock and spy match-condition values, patterns and expected values | Yes  |
| Assertion values, patterns, header names and *contains* text (mocks, spies) | Yes |
| An auth profile's token URL, client ID, scope and username | Yes         |
| Mock response status, headers and bodies | No — served as stored          |
| Recorded traffic and replay             | No                             |
| Pipeline steps and conditions           | Yes, global variables only; a secret as `{{secret.NAME}}`, see [pipelines](pipelines.md#tenant-variables-and-secrets) |

Substitution is one pass: a value that itself contains `{{X}}` is
inserted as it is. A reference with no variable behind it is left
written as it was, except in an auth profile: one with an unresolved reference sends no token request and reports
"unresolved variable {{NAME}} in <field>"; and in a pipeline step, which
fails instead of sending the text.

Pipelines name a secret by its kind, `{{secret.NAME}}`, and refuse a
plain `{{NAME}}` that names a secret; mocks, spies and auth profiles
resolve a secret through `{{NAME}}` as before.

### Creating and deleting environments

The tab opens with
[**Environments**](app:/tenants/{tenant}?tenants_tab=variables): named
sets such as Development or Staging, each with a **Name** (unique per
tenant, up to 100 characters), an optional **Description** and a
**Color** shown as a dot beside the name. **New Environment** and
**Edit** open the same small dialog; **Delete** asks "All variables in
this environment will be deleted." and means it. The rows are listed by
name, ten per page. The API's `is_active` flag on an environment has no
effect anywhere and no control in the tab. Environments follow the same
write rules as variables: tenant admins and test admins, with the
feature licensed.

### Global and environment variables

Two lists follow.
[**Global Variables**](app:/tenants/{tenant}?tenants_tab=variables)
apply everywhere. **Environment Variables** belong to the environment
chosen in the **Environment** select above the list — one environment
at a time, every environment listed — and override a global variable
with the same key. The buttons are **New Variable** on the global list
and **Add Variable** on the environment list; a variable's scope is
fixed when it is created. Both lists show **Key**, **Value**,
**Description** and **Actions** (**Edit**, **Delete**), by key, ten
rows per page.

### Adding a variable

The dialog takes the **Key** (the browser and the server both enforce
the uppercase rule; the message on save is "must contain only uppercase
letters, numbers, and underscores"), the **Value**, a **Description**
and the **Secret (encrypted)** box. The same key may exist once globally
and once in each environment; a second copy in the same scope is refused
with "Global variable with this key already exists" or "Variable with
this key already exists in this environment". Only tenant admins and
test admins may write; a log viewer sees the lists.

### Choosing the environment a test uses

A test picks its environment in the editor's **Environment** field;
**(Global variables only)** is the default. That choice is honoured
when a mock or spy matches and asserts on proxied traffic, and by the
editor's condition preview. Replay substitutes nothing.

### Secrets

Tick **Secret (encrypted)** when adding a variable to store its value
encrypted with the installation's `CLOAK_KEY`. The list shows
`••••••••`, the edit dialog's **Value** field reads **Value (leave
empty to keep current)** and leaving it empty keeps the stored value,
and the API and MCP tools return a mask, never the plaintext. The
plaintext is decrypted only at the moment of substitution.

Unticking the box on an existing secret never reveals the stored value,
for any role: the same save has to carry a new value, which replaces the
secret as plain text, and without one the save is refused with "enter a
new value to make this variable non-secret; the stored secret is not
revealed". The API and the MCP tool follow the same rule. Because the new
value replaces the ciphertext without decrypting it, this works even after
the installation's encryption key changed. A secret that can no longer be decrypted
is left out of substitution entirely, hiding any global value of the
same key, so the reference stays unresolved; the server log names the
affected keys, the tab still shows `••••••••`.

A secret a pipeline step sends is recorded as its reference, never its
value, in the exchange, the pipeline's executions and everything else
that shows them; see
[what a recording shows](pipelines.md#tenant-variables-and-secrets).

Resolved variables are cached in memory per tenant and environment, and
the cache is dropped on every variable create, update or delete and on
every environment delete, on every instance of the installation, so a
change applies to the next request.

The MCP tools are `list_variables`, `get_variable`, `create_variable`,
`update_variable` and `delete_variable`; there are none for
environments, so an environment id comes from the tab's URL or the
JSON:API. A field left out of `update_variable` is left unchanged;
`create_variable` makes a global variable unless an `environment_id` is
given.

## Auth profiles

An authorization profile binds a host pattern to credentials. When a
replay with re-authorization on targets a matching host over https
(see [Which profile applies](#which-profile-applies)),
the proxy fetches an access token, caches it, and writes it into the
request's `Authorization` header before the request leaves the
application. Existing header casing is kept; if the request already
carried an `Authorization` header only its value is replaced, and
duplicate copies are dropped.

Pipelines use them in two places, with the same
[Which profile applies](#which-profile-applies) rule and the same cached
tokens: a [Request](pipelines.md#authorizing-the-call-with-an-auth-profile)
step with **Authorize with the auth profile for this URL** sends its call
with the token of the profile for the call's URL, and makes one more call
with a new token on a `401`; an
[Authorize](pipelines.md#the-authorize-plugin) step puts the token of the
profile for the request's host on your clients' own traffic through the
proxy, and sends the request once more with a new token when the service
answers `401`
([When the service answers 401](pipelines.md#when-the-service-answers-401)).
Both fail the step with `auth_failed` when no profile applies or
no token can be had. Otherwise proxied traffic from your own clients is
not touched, and neither are staleness checks, which send nothing. When
the token cannot be obtained the request is not sent at all — the
replay modal shows the detail — never sent without the
header.

### The Authorization tab

[**Authorization Profiles**](app:/tenants/{tenant}?tenants_tab=authorization)
lists each profile with its **Name**, **Host Pattern**, **Grant Type**,
an **Enabled** or **Disabled** badge and **Token Status**, sorted by
host pattern, ten per page. The status is *no token*, *valid* (a token
with no expiry), *valid until …* in UTC, *expired*, or *last fetch
failed:* with the reason; it is read when the tab opens and after one
of the tab's own actions, so a token that expires while you look at the
page keeps reading *valid until*.

### Testing a profile

The **Fetch token now** button
acquires a token immediately — use it to check a new profile — and
reports "Token fetched for <name>" or "Token fetch failed: <detail>". A
second press within five seconds is not a new fetch: it answers with
the token or error already in hand and says so.

A forced fetch spends the profile's credentials at its token endpoint,
so it needs the `tenant_admin` or `test_admin` role, or a super admin
with the `super_admin_bypass` gate. A user who loses that role while the
tab is open keeps the list and its **Token Status**; the fetch is
refused with "You don't have permission to fetch tokens" and the button
goes.

### Creating, disabling and deleting a profile

**New Profile** opens the form described under
[Profile fields](#profile-fields); press **Fetch token now** afterwards
to prove it works. The pause, pencil and
trash buttons disable, edit and delete; delete asks for confirmation
and drops the profile's cached tokens.

**New Profile**, editing, enabling and deleting need a `tenant_admin`
membership of this tenant. A super admin who is not a member sees the
list and **Fetch token now** only.

### Profile fields

| Field                         | Notes                                                        |
|-------------------------------|--------------------------------------------------------------|
| **Name**                      | Display name                                                 |
| **Host Pattern**              | An exact hostname or IP address, or a `*.suffix` wildcard (`*.ai` included), stored lowercased; no scheme, port, path, mid-name `*` or regular expression — "must be an exact hostname or a *.suffix wildcard" |
| **Grant Type**                | **OAuth2 Client Credentials** (the default), **OAuth2 Password**, **OAuth2 Refresh Token** or **Static Token** |
| **Token URL**, **Client ID**, **Client Secret**, **Scope** | For the three OAuth2 grants; the first two are required ("is required for this grant type"), scope is optional; URL, client ID and scope may contain `{{VARS}}` |
| **Client Auth Method**        | **Send in request body** (the default) or **Basic auth header** |
| **Username**, **Password**    | OAuth2 Password only; the username may contain `{{VARS}}`    |
| **Refresh Token**             | OAuth2 Refresh Token only                                    |
| **Static Token**, **Expires At** | Static Token only: a token you paste, with an optional expiry entered in your local time and shown in UTC |
| **Port**                      | Optional, 1 to 65535. The profile applies to this port only; empty means the scheme's default, 443 — not "any port" |
| **Allow plain http**          | Off by default. Ticked, the token is also sent over plain `http://` (to **Port**, or 80 when it is empty), for a local or test upstream |
| **Authorization Header Prefix** | Written before the token with a space; `Bearer` is filled in for a new profile, and an empty field sends the bare token |
| **Enabled**                   | Disabled profiles are never matched; two disabled profiles may share a pattern, but "An enabled profile with this host pattern already exists" |

The four secrets — client secret, password, refresh token, static token
— are stored encrypted and never shown again; the edit form labels them
**(leave blank to keep current)** and a blank field keeps the stored
one. A secret is required the first time only. Switching a profile's
grant type does not clear the fields of the previous grant, so a
profile switched from OAuth2 to Static Token and back reuses its old
client secret without asking. A blank **Expires At** clears the expiry;
an unparseable one keeps the stored value.

### Which profile applies

A profile's token goes only to `https`, and only to one port. A request
to `https://` matches a profile when its port is the profile's **Port**,
or 443 when that is empty. A request to `http://` matches only a profile
with **Allow plain http** ticked, and then on **Port**, or 80 when it is
empty. Any other scheme never matches, and a request that matches no
profile goes out without an `Authorization` header from this feature.

Among the enabled profiles that pass that test, the exact hostname wins
over a wildcard, and among wildcards the longest suffix wins. A profile
that fails the scheme or port test never hides one that passes.
`*.example.com` matches every host below `example.com` at any depth
(`api.example.com`, `a.b.example.com`) but not `example.com` itself.
The host is compared without regard to case or a trailing dot.

**Behaviour change for existing profiles.** A profile created before
**Port** and **Allow plain http** existed has both empty, so it now
applies only to `https://host/` on port 443. One used against `http://`,
or against another port, stops injecting its token until you set its
**Port** or tick **Allow plain http**; the probe or replay then goes out
without `Authorization` (a pipeline's Request or Authorize step fails
with `auth_failed`).

### Tokens

For the OAuth2 grants the token request is a form-encoded `POST` to the
**Token URL**; a static token needs no request and fails with "static
token is not set" or "static token expired" when it cannot serve.
Tokens are kept in memory per profile and environment:

- a token counts as valid until 30 seconds before its expiry; a response
  without `expires_in` is kept for 5 minutes, and a static token with no
  expiry never expires;
- concurrent requests for a stale token trigger one fetch;
- a failed fetch is remembered for 30 seconds and shown as the profile's
  status; **Fetch token now** bypasses that, subject to its own
  five-second cooldown;
- a refresh-token grant that returns a new refresh token stores it on
  the profile, and instances take turns at this grant, each reading the
  stored token first, so a refresh token that works only once is never
  sent twice;
- editing, disabling or deleting a profile drops its tokens on every
  instance, and a restart clears them all. An instance that missed the
  change, cut off from the others, catches up within five minutes.

The tab's status column and **Fetch token now** work without an
environment, and so do a [replay](replay.md#what-you-can-edit) and a
pipeline's Request or Authorize step:
`{{VARS}}` in a profile then resolve from global variables only.

Failures read "token endpoint returned HTTP <status>" with the server's
`error` and `error_description` when it sent them, "token response
missing access_token", "token endpoint returned a non-JSON response
(HTTP <status>)", "token endpoint unreachable (…)" or, after the
installation's encryption key changed, "stored client secret cannot be
decrypted (encryption key changed?) — re-enter it on the profile"; that
last check runs before any request goes out.

Token requests go out through the proxy, attributed to the tenant, so
they are recorded like any other exchange — with the credentials they
carry replaced by `[REDACTED]` before the row is stored, whatever the
tenant's own redaction settings say: the `Authorization` header, the
client secret, password, refresh token or client assertion in the form
body, and the access, refresh and ID tokens in the response. Every other
field stays, so a failed grant still shows what was asked and the
authorization server's `error`. A body the proxy cannot read in full
(compressed, or larger than the inline limit) is replaced whole.

The fresh `Authorization` header on the replayed request is recorded
as sent. A pipeline's call or request is not: a Request step's call with
Authorize is recorded with its credentials replaced by `[REDACTED]`, and
an Authorize step adds the header to the exchange's redacted headers. A tenant's masking lists start empty: add the header names
and body [masking patterns](recording.md#masking) — the
[Settings tab's](app:/tenants/{tenant}?tenants_tab=settings) defaults
include `authorization`, `client_secret` and `(?i)client_secret=[^&\s]+`
— if you keep that traffic. The proxy verifies the token endpoint's
certificate on its own outbound leg according to the tenant's
[SSL verification](certificates.md#ssl-verification) mode.

The MCP tools are `list_auth_profiles`, `get_auth_profile` (with the
token status, optionally per environment), `create_auth_profile`,
`update_auth_profile` (both take `port` and `allow_http`), `delete_auth_profile`, `set_auth_profile_token`
(a new static token for a Static Token profile) and
`fetch_auth_profile_token`, which reports success or the failure detail
and never returns the token itself. Like the button, it forces a fetch
with the stored credentials, so it needs a `tenant_admin` or
`test_admin` key; a `log_viewer` key reads the status through
`get_auth_profile` and is refused the fetch.
