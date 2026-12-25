# Tenant deletion

Deleting a tenant is deliberately **hard but possible**. The rules live in the
`Tenant` `:destroy` action (`Alternera.Accounts.Validations.TenantDeletable`
and `Alternera.Accounts.Changes.CascadeTenantDeletion`, both built on
`Alternera.Accounts.TenantDeletion`), so the admin UI, the MCP
`delete_tenant` tool and the JSON:API behave identically. Only super admins
(with the `super_admin_bypass` licensed feature) can delete tenants.

## What must be true before a tenant can be deleted

The delete is refused — with a message that names every remaining kind and
its count — until all of these hold:

| Blocker | Why it is manual |
|---|---|
| Tenant is **disabled** | Forces the "are you sure" step. Disabling only sets the flag, whichever way it is done — the admin UI, MCP (`update_tenant_basic`), the JSON:API or a plain Ash update: the tenant's API keys and clients keep their own enabled state and are refused through the tenant for as long as it is disabled. The API keys still have to be **deleted** (they remain blockers); the clients go with the tenant. |
| No **other members** | Every organization member except the acting super admin has been removed. Your own membership is deleted with the tenant. |
| No **environments, variables, tests, pipelines, scenarios, saved searches, auth profiles** | User-authored content. Delete (or export) it first. |
| No **API keys** of the tenant, and no key of any user whose *default tenant* is this one | Operator-issued credentials. Delete them or change their default tenant. |
| No **CA certificates, server certificates, upstream CA / client certificates, proxy client certificates** | Key material is removed deliberately, never as a side effect. Deactivate and delete them first. |
| No **reverse sites** | Live ingress configuration. |

## What is deleted with the tenant

Once the blockers are clear, the destroy removes everything the tenant still
owns:

* clients and their IP addresses — including ones that have been used. The
  per-client "preserve audit trail" rule protects history *inside* a live
  tenant; deleting the tenant is the decision to discard that history;
* all recorded traffic: HTTP exchanges, inbound/outbound connections,
  WebSocket sessions and messages, certificate errors, passthrough stats,
  performance snapshots, pipeline and test executions. The tenant's partitions
  are dropped and its rows in the global default partitions deleted;
* memberships, notifications, rate-limit counters/events, compiled
  pipeline/test modules and compilation status, test-update candidates, scenario
  executions, cleanup stats, metric snapshots, the call counts behind alert
  rules, reverse-site hostnames;
* paper-trail version rows of everything the tenant held (pipelines, tests,
  API definitions, schemas, systems, people, client keys and the rest) and of
  the tenant itself (no destroy version is written);
* files on disk: body storage (`<body_storage_dir>/tenants/<id>` and the
  legacy `<body_storage_dir>/<id>`) and leftover SSL material under
  `<ssl base dir>/tenants/<id>` (`priv/ssl/tenants/<id>` by default; see
  `docs/STORAGE_CONFIGURATION.md`);
* per-node caches (settings, auth, rate limits, pipelines, tests, certificates,
  reverse sites) and pending Oban jobs carrying the tenant id.

Kept on purpose: the fingerprints of client certificates the tenant deleted,
which stop another tenant from registering a certificate its old holder may
still present.

Never touched: user accounts (only their membership goes), Observatory targets,
runs and results (their tenant ids may refer to a remote instance), Oban job
history.

## Runbook

1. Disable the tenant (admin → tenant → *Disable Tenant*, or
   `update_tenant_basic` over MCP, or `PATCH /api/json/tenants/:id/basic`).
   Its proxy traffic and API requests are refused from then on; its API keys
   and clients are left as they are.
2. Click *Delete Tenant*. If it is refused, the message lists what is left,
   e.g. `Tenant cannot be deleted: 3 environments, 1 other member, 2 API keys
   (including keys whose default tenant is this one) remain — remove them
   first`. Remove those items through the normal UI/API/MCP paths and retry.
3. On success you are returned to `/admin`; the audit line
   `Tenant <id> deleted by user <id> (...)` is logged at warning level with
   the purge counts.

## API and MCP

* `DELETE /api/json/tenants/:id` (also reachable as `DELETE /api/tenants/:id`)
  with a personal super-admin API key. Refusals are `409` with
  `code: "tenant_has_dependents"`, the sentence in `detail`, and the
  structured list in `meta.blockers` (`[{"kind": "environments", "count": 3}, …]`).
  Success returns `200` with the deleted resource.
* MCP `delete_tenant` (`super_admin` key): returns the same sentence as the
  tool error, or `{deleted: true, tenant_id}`.

## Adding a table

A new table with a `tenant_id` needs a foreign key to `tenants` with
`ON DELETE CASCADE`, or a place in one of the lists of
`Alternera.Accounts.TenantDeletion` (purged, blocker, kept). Paper-trail
version tables have no such key and go in `@unlinked_purge_tables`. The test
"every public table with a tenant_id" in
`test/alternera/accounts/tenant_deletion_test.exs` reads the database's
catalogue and fails on a table that is in none of them.

## Operations notes

* Partition drops run **after** the transaction commits: inside it every
  `DROP` would hold an ACCESS EXCLUSIVE lock on all ten global traffic parents
  until commit. A drop that fails (logged at error level) leaves an orphan
  partition with no correctness impact; `Partition.Manager.drop_tenant_partitions/1`
  is idempotent and can be rerun by hand.
* The partition maintenance worker deletes (and warns about) any rows in a
  global default partition whose tenant no longer exists, so a late recording
  retry cannot resurrect a deleted tenant's partition.
* Partition names embed only the first 8 hex characters of the tenant id; the
  drop checks the partition's LIST bound and refuses on a mismatch.
