---
title: The API
section: Programmatic access
order: 62
summary: API keys and the JSON:API surface every resource is exposed on.
verified: "0.1.0"
---

Everything the tenant pages manage is also reachable as a JSON:API resource
under `/api/json`, authenticated with an API key. The same keys drive
[MCP](mcp.md#authentication), the [import and export](import-export.md#exporting)
endpoints.

## API keys

### Creating an API key

Keys are created on
[**Settings → API & Integration**](app:/settings?settings_tab=api) with
**Generate API Key**. Fill in an optional **Key Name**, the **Tenant** it
is for, its **Role**, and **Expires In**; the key is shown once — **Save
this API key now. You won't be able to see it again.** — and only a hash
is stored. Keys start with `apikey_`, and the **Client ID** shown in
every list is the key's own id, embedded in the key material.

| Field              | Meaning                                                                                              |
|--------------------|------------------------------------------------------------------------------------------------------|
| **Tenant**         | The tenant the key may act in, one of your enabled memberships. A super admin can choose **— No tenant (Super Admin key) —** instead |
| **Role**           | **Log Viewer**, **Test Admin**, **Administrator** or **Super Admin**; see [what each role may do](members-and-proxy-users.md#what-each-role-may-do) |
| **Default Tenant** | Super-admin keys only: where an MCP session starts                                                   |
| **Expires In**     | 7, 30 (the default), 90 or 180 days or 1 year; an expired key is refused                             |

The **Tenant** select and **Default Tenant** need the `multi_tenant`
feature; without it the form has neither and the key is bound to your
current tenant. A tenant-less **Super Admin** key additionally needs the
`super_admin_bypass` gate.

The role select offers only what your membership in the chosen tenant
allows, and the server checks the same: "role exceeds your membership
level in this tenant", "a tenant must be selected" for a non-super-admin
key without one, "only super admins can create super admin keys", and a
super-admin key cannot be scoped to a tenant; a disabled membership
counts as none here. A key belongs to the user
who created it and stops working the moment that user is disabled. It
acts with the lower of its own role and the role its owner holds in the
tenant now, so lowering, disabling or removing the owner's membership
reaches the key at once
([which role is asked](members-and-proxy-users.md#which-role-is-asked)).

### Extending, regenerating, revoking and deleting a key

A key's expiry cannot be changed: **Regenerate** is the way to extend
one. It asks "The old key is deleted immediately", takes a new
**Expires In** (30 days by default), and replaces the key with a new
one — same name, role, tenant and default tenant, a new secret shown
once and a new client id; the old record is deleted, not kept.
**Revoke** disables a key and keeps the record, shown as **Disabled**
on both lists; **Delete** removes it. On
[the account page](app:/settings?settings_tab=api) **Edit** changes the
**Key Name**, the **Role** (again limited by your membership) and, for a
super-admin key, the **Default Tenant**; the tenant is shown but cannot
change — create a new key for another tenant.

### Managing a tenant's keys

The tenant page's
[**API & Integration**](app:/tenants/{tenant}?tenants_tab=api) tab
(`?tenants_tab=api`, shown to tenant admins with the `multi_user`
feature) lists every key bound to the tenant with its **Name** (with the
creation date and the creator's email), **Client ID** with a copy
button, **Tenant** (with the `multi_tenant` feature), **Expires**,
**Role** (**Super Admin**, **Administrator**, **Test Admin**, **Log
Viewer**), **Default Tenant** and **Status** (**Valid**, **Expired**,
**Disabled**), newest first, ten per page. A super admin with the
`super_admin_bypass` gate also sees the tenant-less super-admin keys of
the tenant's members here, with the same actions; without the gate
those keys are not listed at all. The actions are **Change Role** (the
role only; a super-admin key's role cannot change), **Regenerate**,
**Revoke** and **Delete**. An installation can also mint a key from a
shell: `mix run scripts/create_mcp_api_key.exs <email> [name]` creates a
tenant-less **Log Viewer** key valid for a year, prints it once and
writes it to `mcp_api_key.txt` in the current directory.

### A key for automation

For a CI job or another unattended client:

1. Decide whose key it is. A key belongs to the user who created it and
   dies with that account, so a job that must outlive a person's
   employment wants an account of its own, added to the tenant with the
   smallest role that does the job — **Log Viewer** to read traffic,
   **Test Admin** to write tests.
2. Signed in as that user, **Generate API Key** with the tenant, that
   role and an **Expires In** the job's owner will remember. Copy the
   key at once; it is shown only then.
3. Store it in the job's secret store and check it with the `curl` line
   below: a `200` proves the key, the tenant and the role together.
4. Before it expires — an **API key expiring** [notification](notifications.md#tenant-notifications)
   warns the tenant 30 and 7 days ahead — **Regenerate** it and replace the stored secret;
   the old key stops working in the same step.

### Using a key

Send the key as a bearer token:

```
Authorization: Bearer apikey_...
```

A missing, unknown, expired or revoked key gets `401` with
`{"error":"Unauthorized"}`; the three cases are not distinguished. A key
whose owner still has to replace a temporary password (one set at setup,
by an administrator or from the console) gets `403` with
`{"error":"Password change required"}` on `/api`, `/mcp` and the export
and import routes until the owner signs in and changes it.
Session cookies do not work on `/api`, and authenticated keys are cached
for a minute (`ALTERNERA_PROXY_API_KEY_CACHE_TTL_MS`), though revoking or
deleting a key takes effect at once.

## JSON:API

The JSON:API router is mounted at `/api/json` and, identically, at
`/api`. Its OpenAPI description is at `/api/json/open_api` and a Swagger
UI at `/api/json/swaggerui`; neither needs a key. Requests and responses use the JSON:API media type,
`application/vnd.api+json`.

Tenant-scoped resources live under `/tenants/:tenant_id/...`: tests,
test executions, test versions,
pipelines, proxy users, variables, environments, auth profiles, the four
certificate kinds, reverse sites, exchanges, connections, WebSocket
sessions and messages, and more. The router reads the tenant id from the
path and checks that the key may act in that tenant: a tenant-bound key
only in its own, even in a super admin's hands; a tenant-less key
wherever its owner has an enabled membership, or everywhere for a super
admin with the `super_admin_bypass` gate. Otherwise the answer is `403`
with "You do not have access to this tenant", or `404` "Tenant not
found". A tenant id that is not a UUID answers `400`. The two routes
without a tenant in the path, `GET /tenants` and `GET /users/search`,
answer a tenant-bound key with its own tenant and that tenant's members
only. A disabled tenant answers `403` "This tenant is disabled" for
everything except reading the tenant record and the settings-group
`PATCH` routes such as `/tenants/:id/basic`, which is how a super admin
re-enables it over the API. Whether a tenant is disabled is a super
admin's to change: a `disabled` attribute from anyone else answers `403`,
whichever way it points.

Resources of a gated feature answer `403` without it: variables and
writes to environments (`variables`), auth profiles (`auth_profiles`),
setting a proxy user's pinned versions (`compiled_proxy_users`;
clearing one is always allowed), version reads (`version_history`) and
creating or updating a reverse site or a server certificate
(`reverse_proxy`, `feature_not_licensed`). A `DELETE` on any of these
is never gated, only held to its usual role, because the rows block
deleting the tenant. Gated tenant settings follow the rule
under [gated groups](tenant-settings.md#gated-groups-and-a-licence-lapse).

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

Writes follow the JSON:API shape, `{"data": {"type": "test",
"attributes": {...}}}`, on `POST`, `PATCH` and `DELETE`. Resources with
custom actions expose them as extra routes — for example `POST
/tenants/:tenant_id/tests/from-exchange` builds a mock or spy from a
recorded exchange exactly as the UI does, `POST
/tenants/:tenant_id/pipelines/from-exchange` creates the pipeline
**Create Pipeline** opens the editor on (`exchange_id`, and optionally
`name`, `enabled`, `priority`), and
`POST /tenants/:tenant_id/proxy-client-certificates/generate` returns a
generated access certificate's private key once in the response `meta`.

A pipeline `PATCH` may carry `expected_updated_at`, the pipeline's
`updated_at` as the program last read it, copied exactly: the value
carries microseconds, and a rounded one never matches. When the pipeline was saved
since, the answer is `409` with the code `stale`, and the error's `meta`
gives the current `updated_at` and who saved it; nothing is written.
Without it a `PATCH` writes whatever was saved in between.

Four pipeline routes give a program what the
[pipeline editor](pipelines.md) gives a person, and answer as the MCP
tools of the same purpose do ([Using MCP](mcp.md#building-a-pipeline-from-a-program)):
`GET /tenants/:tenant_id/pipelines/describe` (the plugins and the
pipeline vocabulary as data), `POST …/pipelines/validate` (a pipeline
checked as a save would check it, nothing saved),
`POST …/pipelines/preview` (a pipeline run against a recorded exchange,
nothing sent) and `POST …/pipelines/match-test` (a request run through
the tenant's saved pipelines). They take their arguments flat under
`data` (`{"data": {"exchange_id": "…", "host_pattern": "…"}}`), answer
plain JSON rather than a JSON:API document (`201` for a `POST`), and are
open to every member of the tenant. A pipeline's `callers` field, the
pipelines that call it, is sent only when asked for:
`?fields[pipeline]=name,callers`.

`/tenants/:tenant_id/pipeline-releases` is the
[Releases tab](pipelines.md#releases) for a program, and answers as the
MCP tools of the same purpose do, in the same plain JSON: `GET` the list,
`POST` a ready release (`pipeline_ids`, `name`, `note`; every pipeline
without `pipeline_ids`), `GET …/:id`, `POST …/:id/activate`,
`GET …/:id/export` (the file as YAML, masked for the caller) and
`DELETE …/:id` for a ready release. `POST …/preview-token` (`hours`, at most
720) answers the token, once, and `DELETE …/preview-token` revokes it.
Members read and tenant admins write. Activating and a new token answer an
error while the tenant's release control is off.

Index routes that paginate take `page[limit]` and `page[offset]` (default
100, at most 1000 per page; the traffic resources — exchanges,
connections, WebSocket messages, passthrough statistics, certificate
errors — cap at 250). The tests index and the traffic indexes take no
`filter` or `sort` on their attributes: both would run on the stored
values, which a reader who sees them masked could learn from the order or
the match. A `sort` is ignored there; the exchange index has its own
query parameters, below. Every route, with its method and path, is on
[JSON:API routes](reference-json-api.md).

The exchange index, `GET /tenants/:tenant_id/http-exchanges`, filters on
how an exchange ended
([terminated exchanges](recording.md#terminated-exchanges)) with two
query parameters. `termination` takes `completed`, `terminated` (any of
the four), or one or more of `client_aborted`, `upstream_aborted`,
`proxy_refused` and `proxy_error` separated by commas;
`termination_phase` takes `request_body`, `awaiting_response_head` or
`response_body`. A value outside those lists is ignored rather than
refused. Each exchange carries `termination`, `termination_phase`,
`termination_reason`, `response_delivered_bytes` and
`response_advertised_bytes` among its attributes; the first three are
`null` on an exchange that completed.

`trace_id` lists one trace's exchanges ([traces](recording.md#traces)):
32 hexadecimal digits, the id with dashes, or a whole `traceparent`. Each
exchange carries `trace_id`, the trace it stores (`null` when the trace is
its own id), and `effective_trace_id`, its trace as 32 digits either way.

A few controllers sit beside the JSON:API and take the same key:
`/api/tenants/:tenant_id/export`, the per-object export routes and
`/import/validate` and `/import/apply` for
[import and export](import-export.md#importing).
