---
title: The API
section: Programmatic access
order: 62
summary: API keys, the JSON:API surface every resource is exposed on, and the state of GraphQL.
verified: "0.1.0"
---

Everything the tenant pages manage is also reachable as a JSON:API resource
under `/api/json`, authenticated with an API key. The same keys drive
[MCP](mcp.md#authentication), the [import and export](import-export.md#exporting)
endpoints and scenario webhooks.

## API keys

Keys are created on **Settings → API & Integration** with **Generate API
Key**. Fill in a name, the tenant it is for, its **Role**, an optional
**Default Tenant** and an expiry; the key is shown once — **Save this API
key now. You won't be able to see it again.** — and only its hash is
stored. Keys start with `apikey_`.

| Field              | Meaning                                                                                              |
|--------------------|------------------------------------------------------------------------------------------------------|
| **Tenant**         | The tenant the key may act in. A super admin can choose **— No tenant (Super Admin key) —** instead  |
| **Role**           | `log_viewer` (read), `test_admin` (also tests, rules, scenarios), `tenant_admin` (also settings, members, certificates), `super_admin` |
| **Default Tenant** | Where a tenant-less key starts; used by MCP clients                                                   |
| **Expires**        | 7, 30, 90, 180 or 365 days; an expired key is refused                                                |

A key's role cannot exceed your own membership role in that tenant, only a
super admin can create super-admin keys, and a super-admin key cannot be
scoped to a tenant. A key belongs to the user who created it and stops
working when that user is disabled.

The tenant page's **API** tab lists every key bound to the tenant with its
**Name**, **Client ID**, **Expires**, **Role**, **Default Tenant** and
**Status**, and offers **Change Role**, **Regenerate** (a new secret with a
fresh expiry, shown once), **Revoke** and **Delete**. An installation can
also mint one from a shell: `mix run scripts/create_mcp_api_key.exs
<email> [name]`.

Send the key as a bearer token:

```
Authorization: Bearer apikey_...
```

## JSON:API

The JSON:API router is mounted at `/api/json` and, identically, at
`/api`. Its OpenAPI description is at `/api/json/open_api` and a Swagger
UI at `/api/json/swaggerui`; neither needs a key. Requests and responses
use the JSON:API media type, `application/vnd.api+json`.

Tenant-scoped resources live under `/tenants/:tenant_id/...`: tests,
test executions, test versions, scenarios, scenario executions, routing
rules, proxy users, certificates, reverse sites and more. The router reads
the tenant id from the path, checks that the key may act in that tenant — a
tenant-bound key only in its own, a super-admin key everywhere — and
refuses with `403` otherwise.
A disabled tenant answers `403` for everything except reading the tenant
record and the settings-group `PATCH` routes such as
`/tenants/:id/basic`, which is how it is re-enabled over the API.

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
/tenants/:tenant_id/tests/from-exchange` builds a mock, spy or probe from a
recorded exchange exactly as the UI does, and
`POST /tenants/:tenant_id/proxy-client-certificates/generate` returns a
generated access certificate's private key once in the response `meta`.
Index routes that paginate take `page[limit]` and `page[offset]` (default
100, at most 1000 per page). Every route, with its method and path, is on
[JSON:API routes](reference-json-api.md).

A few controllers sit beside the JSON:API and take the same key:
`/api/tenants/:tenant_id/export` and `/import/*` for
[import and export](import-export.md#importing), and
`/api/webhooks/scenarios/:token` to
[trigger a scenario](scenarios.md#scenarios).

## GraphQL

There is no usable GraphQL API in this build. A GraphQL endpoint is
mounted at `/gql` with a playground at `/gql/playground`, but its schema
exposes no resources — only a placeholder `sayHello` query — and it
authenticates with a browser session token, not an API key. Use the
JSON:API or MCP instead.

## Screenshots

![Api keys](images/api-keys-light.png#gh-light-mode-only)
![Api keys](images/api-keys-dark.png#gh-dark-mode-only)
