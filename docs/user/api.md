---
title: The API
section: Programmatic access
order: 62
summary: API keys and the JSON:API surface every resource is exposed on.
verified: "0.9.0"
---

Everything the tenant pages manage is also reachable as a JSON:API
resource under `/api/json`, authenticated with an API key. The same keys
drive [MCP](mcp.md#authentication) and the
[import and export](import-export.md#exporting) endpoints. This page
covers creating and managing keys, and what the JSON:API adds to the
generated [route list](reference-json-api.md).

## API keys

### Creating an API key

Create a key on
[**Settings → Your API keys**](app:/settings?settings_tab=api) with
**Generate API Key**:

| Field                     | Meaning                                                                                              |
|---------------------------|------------------------------------------------------------------------------------------------------|
| **Key Name (Optional)**   | A label such as *CI pipeline*                                                                        |
| **Tenant**                | The tenant the key may act in, one of your memberships. A super admin can choose **— No tenant (Super Admin key) —** instead |
| **Role**                  | **Log Viewer**, **Developer**, **Administrator** or, for a tenant-less key, **Super Admin**; see [what each role may do](members-and-clients.md#what-each-role-may-do) |
| **May see masked values** | With the `masking_access` gate: the key reads recorded values unmasked ([details](members-and-clients.md#may-see-masked-values)) |
| **Default Tenant (Optional)** | Tenant-less keys only: where an MCP session starts                                               |
| **Expires In**            | 7, 30 (the default), 90 or 180 days, or 1 year; an expired key is refused                            |

The **Tenant** and **Default Tenant** selects need the `multi_tenant`
feature; without it the key is bound to your current tenant. A
tenant-less **Super Admin** key also needs the `super_admin_bypass` gate.

The key is shown once — "Save this API key now. You won't be able to see
it again." — and only a hash is stored. Keys start with `apikey_`; the
**Client ID** in every list is the key's own id.

The **Role** select offers only what your membership in the chosen
tenant allows, and the server checks the same: "role exceeds your
membership level in this tenant", "a tenant must be selected", "only
super admins can create super admin keys" and "super admin keys cannot
be scoped to a tenant". A disabled membership counts as none.

A key belongs to the user who created it and stops working the moment
that user is disabled. It acts with the lower of its own role and the
role its owner holds in the tenant now, so lowering, disabling or
removing the owner's membership reaches the key at once
([which role is asked](members-and-clients.md#which-role-is-asked)).

### Using a key

Send the key as a bearer token:

```
Authorization: Bearer apikey_...
```

A missing, unknown, expired or revoked key gets `401`
`{"error":"Unauthorized"}`; the cases are not distinguished. While the
key's owner still has to replace a temporary password (one set at setup,
by an administrator or from the console), `/api`, `/mcp` and the export
and import routes answer `403` `{"error":"Password change required"}`.
The key the in-app assistant works with is refused on all of `/api`
(`403`): it is for `/mcp`, where the tenant's data access level applies.
Session cookies do not work on `/api`; on `/api/json` the signed-in
browser session works only with its CSRF token, which is how the
interactive browser under [JSON:API](#jsonapi) calls it. An
authenticated key is cached
for a minute (`ALTERNERA_API_KEY_CACHE_TTL_MS`), but revoking,
re-roling or deleting it takes effect at once.

### Extending, regenerating, revoking and deleting a key

A key's expiry cannot be edited; **Regenerate** extends it. The dialog
warns "The old key is deleted immediately" and takes a new **Expires
In** (30 days by default). The new key keeps the name, role, tenant,
default tenant and **May see masked values**, and gets a new secret,
shown once, and a new Client ID; the old record is deleted.

**Revoke** disables a key and keeps its record, listed as **Disabled**;
**Delete** removes it. On the
[**Your API keys**](app:/settings?settings_tab=api) list, **Edit** changes
the **Key Name**, the **Role** (again limited by your membership) and,
for a tenant-less key, the **Default Tenant**. The tenant cannot change:
create a new key for another tenant.

### Managing a tenant's keys

The tenant page's
[**Member API keys**](app:/tenants/{tenant}?tenants_tab=api) section
(tenant admins, with the `multi_user` feature) lists every key bound to
the tenant, newest first, ten per page: **Name** (with the creation date
and the creator's email), **Client ID**, **Tenant** (with
`multi_tenant`), **Expires**, **Role**, **Default Tenant** and
**Status** (**Valid**, **Expired**, **Disabled**). The actions are
**Change Role** (a super-admin key's role cannot change),
**Regenerate**, **Revoke** and **Delete**. A super admin with the
`super_admin_bypass` gate also sees the tenant-less super-admin keys of
the tenant's members here, with the same actions.

An installation can also mint a key from a shell:
`mix run scripts/create_mcp_api_key.exs <email> [name]` creates a
tenant-less **Log Viewer** key valid for a year, prints it once and
writes it to `mcp_api_key.txt` in the current directory.

A super admin's key can also come from the server's console, printed
once and valid for 30 days:
`bin/alternera_server rpc "Alternera.Admin.mint_api_key()"` while the
server runs, `bin/alternera_server eval "Alternera.Release.mint_api_key()"`
while it is stopped. Both take the super admin's email when there is
more than one, and the number of days (up to 365) after it.

### A key from a password

`POST /api/auth/api-keys` trades an email and password for a new key,
with no browser: what the [command-line client](cli.md)'s `login` does.
It takes:

- `email` and `password`;
- `tenant`: the key's tenant, by id, slug or name, among the tenants you
  are in; a value shaped like an id is read as an id. `tenant_id` is
  read the same way when `tenant` is not sent;
- `name` (default *alternera cli*);
- `expires_in_days` (default 90, at most 365).

It answers the key once, with `201`:

```json
{"data": {"api_key": "apikey_…", "expires_at": "…", "role": "tenant_admin",
          "tenant_id": "…", "email": "ops@example.com"}}
```

The key gets your role in the tenant, a super admin's too: their
membership's role there, and a tenant they are not a member of answers
`403` as anyone's does. A super admin who names no tenant gets a
**Super Admin** key. Anyone else must name a tenant. The
sign-in is the sign-in page's own, with its limit on failed attempts: a
wrong email or password answers `401` without saying which, too many
failures `429`, a tenant you are not a member of `403`, and an account
whose password must be changed first `403`: sign in on the web once.
Changing or resetting the password disables every key its owner holds,
the ones made this way included.

### Tenants, users and members

Plain JSON routes, beside the JSON:API, set up an installation
from a script:

- `POST /api/admin/tenants` with `name` and optionally `slug` creates a
  tenant (a **Super Admin** key with no tenant).
- `POST /api/admin/users` with `email`, `password` and optionally `name`
  creates an account (a **Super Admin** key with no tenant). A super
  admin's key for one tenant acts there as its **Administrator** and is
  refused here.
- `GET /api/admin/users` lists the accounts as `id`, `email`, `name`,
  `super_admin` and `disabled` (a **Super Admin** key with no tenant).
- `POST /api/admin/api-keys` with `tenant` (id, slug or name) and
  optionally `name` and `expires_in_days` makes a key of your own for a
  tenant you are a member of, with your role there, and answers it once
  with `201` and the body [a key from a password](#a-key-from-a-password)
  answers. It
  takes a key with no tenant, the one the
  [server's console](#creating-an-api-key) prints, say, so a setup script
  needs no password. The new key lives as long as `expires_in_days` says,
  whatever is left of the key that asked for it, and disabling that key
  leaves the new one working: disable each on its own. `GET /api/admin/api-keys` lists your own keys as
  `id`, `name`, `role`, `tenant_id`, `expires_at` and `disabled`, without
  their secrets.
- A tenant's slug changes with a `PATCH` of `/api/json/tenants/:id/basic`,
  a **Super Admin** key's alone.
- `GET /api/tenants/:tenant_id/members` lists the members by email,
  role and whether the membership is `disabled`, `PUT /api/tenants/:tenant_id/members/:email` with `role`
  (`tenant_admin`, `developer` or `log_viewer`) adds one (`201`) or
  changes their role (`200`), and `DELETE` removes one (`204`), as
  **Members** does for a tenant **Administrator**. The email matches in
  any case, with surrounding spaces ignored; removing yourself is
  refused (`403`). A key below **Administrator** in the tenant is refused
  (`403`) before the email is looked up. For an **Administrator**, `PUT`
  and `DELETE` answer `404` "no user with that email" when no account
  has the email (a member is never created with its account), and
  `DELETE` answers `404` when the account is not a member of the tenant.
  A `role` outside the three answers `400`.

### A key for automation

For a CI job or another unattended client:

1. Decide whose key it is. A key dies with the account that created it,
   so a job that must outlive a person's employment needs an account of
   its own, added to the tenant with the smallest role that does the
   job — **Log Viewer** to read traffic, **Developer** to write tests and
   pipelines.
2. Signed in as that user, **Generate API Key** with the tenant, that
   role and an **Expires In** the job's owner will remember. Copy the
   key at once.
3. Store it in the job's secret store and check it with the `curl` line
   under [JSON:API](#jsonapi): a `200` proves the key, the tenant and
   the role together.
4. Before it expires — an **API key expiring**
   [notification](notifications.md#tenant-notifications) warns the
   tenant 30 and 7 days ahead — **Regenerate** it and replace the stored
   secret; the old key stops working in the same step.

## JSON:API

The JSON:API is mounted at `/api/json` and, identically, at `/api`. Its
OpenAPI description is at `/api/json/open_api` and an interactive
browser of it at `/api/json/swaggerui`; neither needs a key. The browser's
**Try it out** runs as you, the user signed in to the proxy in the same
browser, with your roles in the tenant you name in the path; signed out, it
answers 401. Requests and responses use
the JSON:API media type, `application/vnd.api+json`. Every route, with
its method and path, is on [JSON:API routes](reference-json-api.md).

List the tests of tenant Acme:

```bash
curl -H "Authorization: Bearer $API_KEY" \
     -H "Accept: application/vnd.api+json" \
     "http://localhost:4000/api/json/tenants/$TENANT_ID/tests"
```

```json
{
  "data": [
    {
      "type": "test",
      "id": "0192f0d2-…",
      "attributes": {
        "name": "GET /v1/status",
        "type": "mock",
        "enabled": true,
        "priority": 100,
        "status_code": 200
      }
    }
  ]
}
```

Writes use the JSON:API shape, `{"data": {"type": "test",
"attributes": {...}}}`, on `POST`, `PATCH` and `DELETE`.

### Tenant access

Tenant-scoped resources live under `/tenants/:tenant_id/...`: tests,
test executions, test versions, pipelines, clients, variables,
environments, auth profiles, the four certificate kinds, reverse sites,
exchanges, connections, WebSocket sessions and messages, specs, requests,
tasks, messages, documents, systems, people, alerts, schemas, recipes and
more. The
router reads the tenant id from the path and checks that the key may
act in that tenant: a tenant-bound key only in its own, even in a super
admin's hands; a tenant-less key wherever its owner has an enabled
membership, or everywhere for a super admin with the
`super_admin_bypass` gate. Otherwise the answer is `403` "You do not
have access to this tenant" or `404` "Tenant not found"; a tenant id
that is not a UUID answers `400`. The two routes without a tenant in the
path, `GET /tenants` and `GET /users/search`, answer a tenant-bound key
with its own tenant and that tenant's members only.

A disabled tenant answers `403` "This tenant is disabled" to everything
except reading the tenant record and the settings-group `PATCH` routes
such as `/tenants/:id/basic`, which is how a super admin re-enables it
over the API. Only a super admin may change whether a tenant is
disabled: a `disabled` attribute from anyone else answers `403`,
whichever way it points.

### Masked values

Recorded values are [masked](recording.md#masking) in every answer,
that of a write included, unless the key may see them
([who that is](recording.md#who-sees-the-recorded-values)).

### Gated resources

Resources of a gated feature answer `403` without it: writes to
environments (`environments`; a variable of an environment is refused as
invalid instead), setting a client's or reverse site's
`environment_id` to any environment but the built-in Saved one
(`environments`; clearing it is always allowed), making a release live
in, or rolling it back in, a named environment (`environments`, as
`feature_not_licensed`), setting a client's
pinned mock or spy version (`compiled_clients`; clearing one is
always allowed) and version reads (`version_history`). A `DELETE` of an
environment is never gated, only held to its usual role, because the
rows block deleting the tenant. The built-in Saved environment
(`builtin: true`) cannot be deleted at all, and goes with its tenant.
Gated tenant settings follow the rule under
[gated groups](tenant-settings.md#gated-groups-and-a-licence-lapse).

### What changed since

A script that keeps another installation in step asks each list for what
changed, instead of reading everything again:

```bash
curl -H "Authorization: Bearer $API_KEY" \
     -H "Accept: application/vnd.api+json" \
     "http://localhost:4000/api/json/tenants/$TENANT_ID/specs?updated_since=2026-12-24T08:00:00Z"
```

`updated_since` takes a time with its zone and keeps the records changed
at or after it. It works on every kind an export holds one of:
`pipelines`, `tests`, `recipes`, `schemas`, `api-definitions`, `specs`,
`requests`, `systems` and `people`; and on `clients`, `reverse-sites`,
`environments`, `variables`, `request-types`, `tasks`, `messages`,
`documents`, `alerts`, `own-alert-rules`, `solved-before`,
`spec-scenarios`, `spec-links`, `system-endpoints` and `system-roles`.

- A change to a part counts as a change of its record: a scenario of its
  spec; a message, document or task of its request, system or person; an
  endpoint of its system; a pipeline test or a trigger of its pipeline; an
  example or a release of its API definition. Removing the part counts too. Such a
  record has `changed_at`, the time the filter compares, beside its own
  `updated_at`, which stays the value a save checks. The one exception is
  a part that goes along with something else that was deleted: deleting a
  pipeline test that proves a scenario leaves the spec's `changed_at`.
- A deleted record is not reported. Read the list without the filter now
  and then, and compare the ids: the ones missing are gone.
- Note the time before you ask, and send that one next time. Ask from a
  minute earlier than that, so that a save under way while you read is not
  missed; importing a record twice changes nothing.
- Ids differ between installations; names do not. Export the changed
  records ([one at a time or together](import-export.md#exporting)) and
  import them there: links between records are held by name.

### Operations

What the [MCP tools](mcp.md) do beyond reading and writing one record is a
route as well, running the same operation with the same roles, licence
gates and masking: saving a whole spec with its scenarios, submitting a
request, finishing a task, searching the traffic, checking a set of
pipeline changes. The [route list](reference-json-api.md) has them under
**Operations**, each with its tool's description.

```bash
curl -X POST -H "Authorization: Bearer $API_KEY" \
     -H "Content-Type: application/vnd.api+json" \
     -d '{"data": {"title": "Map the fields", "system": "erp"}}' \
     "http://localhost:4000/api/json/tenants/$TENANT_ID/tasks"
```

- The arguments go flat under `data`; those of a `GET` or a `DELETE` go in
  the query. One the operation does not have is refused with `400`, in
  either place.
- Where a path names a record (`/specs/:spec/details`), it takes the id or
  the name, encoded (`shop%2FOrder`).
- The answer is the tool's, as plain JSON, `201` for a `POST`.
- What an operation refuses answers `422` with the code `refused` and the
  reason in words; a role that is too low `403`, a missing licence `403`
  with the code `feature_not_licensed`, and an operation of a feature or
  plugin that is off `404`.
- A tool the tenant [turned off](assistant.md#context-and-notes) is off for
  the models that read the tool list; its route still works for a program.
- These routes take an API key only, not a signed-in browser session, so
  the interactive browser's **Try it out** is refused on them.

Reading is better done on the record's own list (`/specs`, `/requests`),
which filters, sorts and pages; the operations beside it (`…/search`,
`…/details`) answer as the tools do, worked out for a reader: names
instead of ids, and a record with its parts.

### Custom actions

Resources with custom actions expose them as extra routes:

- `POST /tenants/:tenant_id/tests/from-exchange` builds a mock or spy
  from a recorded exchange, as the UI does.
- `POST /tenants/:tenant_id/pipelines/from-exchange` creates the
  pipeline **Create Pipeline** opens the flow on (`exchange_id`, and
  optionally `name`, `enabled`, `priority`).
- `POST /tenants/:tenant_id/proxy-client-certificates/generate` returns
  a generated access certificate's private key, once, in the response
  `meta`.

### Pipelines

A pipeline `PATCH` may carry `expected_updated_at`, the pipeline's
`updated_at` as the program last read it, copied exactly: the value
carries microseconds, and a rounded one never matches. When the
pipeline was saved since, nothing is written and the answer is `409`
with the code `stale`; the error's `meta` gives the current `updated_at`
and who saved it. Without it a `PATCH` writes over whatever was saved in
between. A pipeline's `callers` field, the pipelines that call it, is
sent only when asked for: `?fields[pipeline]=name,callers`.

These routes give a program what the [pipeline editor](pipelines.md)
gives a person, and answer as the MCP tools of the same purpose do
([Using MCP](mcp.md#building-a-pipeline-from-a-program)):

| Route | What it does |
|-------|--------------|
| `GET …/pipelines/describe` | The plugins and the pipeline vocabulary as data |
| `POST …/pipelines/validate` | Checks a pipeline as a save would; nothing saved |
| `POST …/pipelines/preview` | Runs a pipeline against a recorded exchange; nothing sent |
| `POST …/pipelines/match-test` | Runs a request through the tenant's saved pipelines |
| `POST …/pipelines/run-step` | Plays one Request step for real and saves its output for later previews |
| `POST …/pipelines/use-recorded-call` | Saves as a step's output the call it made on live traffic, sending nothing |
| `POST …/pipelines/forget-step-output` | Drops a played step's saved output |

They take their arguments flat under `data`
(`{"data": {"exchange_id": "…", "host_pattern": "…"}}`) and answer plain
JSON rather than a JSON:API document (`201` for a `POST`). Every member
of the tenant may call the first four; playing a step needs the right to
edit the pipeline.

`/tenants/:tenant_id/pipeline-releases` is the
[Releases tab](pipelines.md#releases) for a program, in the same plain
JSON. Members read; tenant admins and developers write, and a tenant
admin alone switches release control, which is a setting of the tenant:

| Route | What it does | Who, and what it needs |
|-------|--------------|------------------------|
| `GET …/pipeline-releases` | The list | A member |
| `POST …/pipeline-releases` | Creates a ready release from `pipeline_ids`, `version`, `name` and `note`: every pipeline without `pipeline_ids`, the next minor version without `version` | A tenant admin or a developer |
| `GET …/:id` | One release, with its `variables` and `may_read_other_variables` (below) | A member |
| `POST …/:id/activate` | Makes the release live in the default environment | A tenant admin or a developer; release control on; no variable missing or of the other kind |
| `POST …/:id/activate` with an `environment_id` | Makes any release live in that [environment](variables-and-auth-profiles.md#environments) alone, and answers the release with `environment_id`, `environment_items` (what the environment now runs) and `environment_activated_at` | A tenant admin or a developer; no release control needed; the `environments` gate |
| `POST …/:id/promote` | Makes a release live in the next environment after the furthest one it is live in, skipping those that follow saves, the default one last; answers the release with `environment` (`id`, `name`; `id` null for the default one) | A tenant admin or a developer; release control for the default environment |
| `POST …/:id/rollback` with an `environment_id` | Goes back to a release in that environment, to the set it served there when it was last made live in it | A tenant admin or a developer; the `environments` gate |
| `POST …/:id/rollback` without one | Goes back to a release in the default environment, as a new release with its set | A tenant admin or a developer; release control on |
| `GET …/:id/export` | The file as YAML, masked for the caller | A tenant admin or a developer |
| `DELETE …/:id` | Deletes a ready release | A tenant admin or a developer |
| `GET …/environments` | The environments in the order promotion follows, with what each runs (below) | A member |
| `POST …/control` | Takes `release_control` and switches it as the tab's switch does; answers it and the active release | A tenant admin: the switch is a tenant setting |

Activating or rolling back in the default environment answers an error
while the tenant's release control is off. The two `environments` gates
answer as [gated resources](#gated-resources) says.

Each release answers `api_versions`, the version of each API definition
it recorded (`api_definition`, `version`). `GET …/:id` also answers:

- `variables`: each tenant variable the release's pipelines reference,
  with its `status` (`present`, `differs`, `missing` or `wrong_kind`);
- `may_read_other_variables`.

Activating answers an error naming the variables that are missing or of
the other kind until they are created through the variables API.

`GET …/environments` answers each environment with:

- `id`, `name` and `color`;
- `source`: `saves`, `releases` or `default`;
- `release`: `id`, `number`, `version` and `name`;
- `follows_default` and `activated_at`;
- `pipelines`: pipeline id => revision it runs;
- `compile`: for an environment that runs a release of its own, `state`
  (null before any compile, `compiling`, `compiled` or `failed`),
  `version` and `error`
  ([compiled environments](variables-and-auth-profiles.md#compiled-environments));
  null for the others.

### Trusted roots

The [trusted roots](admin-users-and-tenants.md#trusted-roots) answer in
the same plain JSON, their arguments flat under `data`. The
installation's roots are under `/trusted-roots`, for a super admin of an
installation with the Admin page (a key needs the `super_admin` role):

| Route | What it does |
|-------|--------------|
| `GET /trusted-roots` | The roots of the host's store of the instance that answers (`status`, `search` narrow them), whether each is blocked, `removed_by_mozilla` (with `mozilla_removed_in` and `mozilla_removal_ref`), `removed_still_trusted`, and the settings |
| `POST /trusted-roots/status` | Sets a root `enabled` or `disabled`, by `fingerprint` |
| `PATCH /trusted-roots/options` | `dropped_policy` (`flag`, `disable`) and `check_interval` (`off`, `daily`, `weekly`, `monthly`; a schedule is licensed) |
| `POST /trusted-roots/review` | Decides about roots Mozilla removed, by `fingerprints`: `decision` `disable` (no tenant trusts them) or `keep` (trusted, no longer flagged) |
| `GET /trusted-roots/blocked` | The blocklist |
| `POST /trusted-roots/blocked` | Blocks `certificate`, a PEM certificate or its SHA-256, with `label` and `note` |
| `DELETE /trusted-roots/blocked/:id` | Unblocks |
| `POST /trusted-roots/check-update` | Downloads Mozilla's list of removed roots: `removed`, the roots it newly names (each with `trusted`), `restored`, the ones it no longer names, and its `sha256`; writes nothing |
| `POST /trusted-roots/apply-update` | Applies it, given the `sha256` the check answered; refused when the list changed since. Adds no root; `disabled` names the roots the policy turned off for every tenant, `tenants_disabled` those turned off per tenant |

A tenant's own narrowing is under `/tenants/:tenant_id/trusted-roots`:
`GET` answers every root with `trusted` and, when it is not,
`off_reason`, and `removed_by_mozilla`, the tenant's `dropped_policy`
and both blocklists; `POST …/trust` (`fingerprint`, `trusted`) turns a
root off or back on for the tenant; `PATCH …/options` sets
`dropped_policy` (`inherit`, or `disable` to turn off for the tenant the
roots Mozilla removed);
`POST …/blocked` and `DELETE …/blocked/:id` keep its blocklist. Members
read and tenant admins write, as on the
[**Verification** page](certificates.md#trusted-roots-for-a-tenant).

### Pagination and filters

Index routes that paginate take `page[limit]` and `page[offset]`
(default 100, at most 1000 per page). The tests index and the traffic indexes take no
`filter` or `sort` on their attributes: both would run on the stored
values, and a reader who sees them masked could learn from the order or
the match. A `sort` is ignored there; the exchange index has its own
query parameters instead.

The exchange index, `GET /tenants/:tenant_id/http-exchanges`, filters
on how an exchange ended
([terminated exchanges](recording.md#terminated-exchanges)):

- `termination` takes `completed`, `terminated` (any of the four), or
  one or more of `client_aborted`, `upstream_aborted`, `proxy_refused`
  and `proxy_error` separated by commas.
- `termination_phase` takes `request_body`, `awaiting_response_head` or
  `response_body`.

A value outside those lists is ignored rather than refused. Each
exchange carries `termination`, `termination_phase`,
`termination_reason`, `response_delivered_bytes` and
`response_advertised_bytes`; the first three are `null` on an exchange
that completed.

`trace_id` lists one trace's exchanges ([traces](recording.md#traces)):
32 hexadecimal digits, the id with dashes, or a whole `traceparent`.
Each exchange carries `trace_id`, the trace it stores (`null` when the
trace is its own id), and `effective_trace_id`, its trace as 32 digits
either way.

`correlation_id` lists the exchanges with one value of the tenant's
correlation header ([correlation IDs](recording.md#correlation-ids)),
given whole. Each exchange carries `correlation_id`, `null` when it
recorded none.

### Resources [pro]

The records of [resources](resources.md) are served under
`/tenants/:tenant_id/resources/<package>/<resource>`, for example
`GET /api/json/tenants/$TENANT_ID/resources/finance/currency`, for the
resources whose definition exposes them; the
[JSON:API reference](reference-json-api.md) lists the routes this
installation has. A record's type is `<package>.<resource>`
(`finance.currency`), and its attributes are the resource's own, without
the tenant. A record that refers to another one names it by that
record's key, never by its internal id: an exchange rate has
`base_currency_code` and `quote_currency_code` (`"EUR"`), which you send
to create or change it and filter on (`filter[quote_currency_code]=SEK`).
A key no record of the tenant has answers `400` on that attribute.

- `GET` on the collection lists the records: `filter[code]=SEK`,
  `sort=-code`, and `page[limit]` (default 50, at most 200) with
  `page[offset]`.
- `GET …/:id` reads one record, or answers `404`.
- `POST` creates and `PATCH …/:id` updates a record; an invalid value
  answers `400` with the attribute in `source.pointer`, and a key another
  record of the tenant already has is one of those errors.
- `DELETE …/:id` deletes a record and answers it; while other records
  still refer to it the answer is `409` with the code `referenced`.

Any role in the tenant reads; writing needs `tenant_admin`, for a key its
effective role. Without the `resources` gate these routes answer `404` and
leave the OpenAPI document, unlike the gated resources above, which answer
`403`; the records stay.

### Export and import

A few controllers sit beside the JSON:API and take the same key, which
needs the `developer` role or above to export:
`/api/tenants/:tenant_id/export`, `/export/selection` for records you
choose, one record's `/<kind>/:id/export` (by id or name), and
`/import/validate`, `/import/apply` and `/import/groups`; see
[every export](import-export.md#every-export),
[exporting a selection](import-export.md#exporting-a-selection-over-the-api)
and [importing over the API](import-export.md#importing-over-the-api).
