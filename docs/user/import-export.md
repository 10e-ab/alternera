---
title: Import and export
section: Programmatic access
order: 60
summary: Move tests, rules and tenant settings between tenants and installations as YAML.
verified: "0.1.0"
---

Tests, routing rules and tenant settings can leave a tenant as YAML and be
loaded into another. The format is versioned (`format_version: 1`); an
older file is migrated on the way in, a newer one is refused with a message
saying which version this installation supports.

What travels:

| Resource         | Included                                                                                              | Not included                                  |
|------------------|-------------------------------------------------------------------------------------------------------|-----------------------------------------------|
| Tests            | Id, name, type, priority, enabled, labels, conditions, assertions, ignore rules, request and response incl. bodies, probe target and timeout | Executions, staleness candidates, version history |
| Routing rules    | Id, name, host pattern, priority, enabled, continue flag, conditions, request and response transformations, metadata | Compiled versions, executions                 |
| Tenant settings  | Every settings group: recording, protocol, pool, masking, redaction, retention, storage, monitor, connection quota, testing, reverse proxy | The tenant's name and disabled flag           |

Nothing else is exported: no certificates or keys, no variables or auth
profiles, no scenarios, no proxy users or members, and no recorded traffic.

## Exporting

Every export is a browser download authenticated by your session, scoped
to the tenant you are working in:

| Where                                   | Button / URL                    | Produces                                     |
|-----------------------------------------|---------------------------------|----------------------------------------------|
| Test Management header                  | **Export** (`/export/tests`)    | ZIP of every test                            |
| Rules page header                       | **Export** (`/export/rules`)    | ZIP of every rule                            |
| Tenant page, Configuration tab          | `/export/all?tenant_id=<id>`    | ZIP of tests, rules and settings             |
| Tenant page, Configuration tab          | `/export/settings?tenant_id=<id>` | Settings only                              |
| `/export/tests/<id>`, `/export/rules/<id>` | —                            | One resource as a single YAML file           |

The ZIP is laid out for reading and for version control:

```
meta.yaml              format version, export time, source tenant, counts
settings.yaml
rules/<name>.yaml
tests/<type>/<name>.yaml
bodies/<sha256>.bin
```

Bodies keep their bytes. A text body up to 64 KiB is inlined in the test's
YAML; a larger text body, and every binary body, is written to
`bodies/<sha256>.bin` and referenced from the YAML as
`body_ref: sha256:<hash>`. File-backed bodies are read from disk for this,
and file content that is not valid UTF-8 is treated as binary so it is never
inlined. A single-file YAML export therefore carries only inline bodies;
use the ZIP when large or binary bodies matter.

Settings are grouped by the same field groups the tenant page shows, one
section each, so a file is readable next to the Configuration tab. Redaction
gets its own section although it is imported through the masking action —
redaction is destructive at record time, and the file should make that
visible.

The same exports are available to API keys under
`/api/tenants/:tenant_id/export`, `/tests/export`, `/tests/:id/export`,
`/rules/export`, `/rules/:id/export` and `/settings/export`
([API keys](api.md#api-keys)).

## Importing

**Import** on the Test Management header opens `/import`, a three-step
page: **1. Upload**, **2. Preview**, **3. Results**. It imports into your
current tenant; the tenant page links to it with `?tenant_id=` for another
tenant you are an enabled member of. The file may be a ZIP or a single
YAML file, up to 50 MB.

The preview validates the file and counts what would happen — **New**,
**Changed**, **Unchanged** — per resource type, with a **Changes** list
showing the field-level diff of every update. When the file carries more
than one kind of resource, **Include:** checkboxes for **Tests**, **Rules**
and **Settings** let you leave a group out. Nothing is written until you
apply.

A resource in the file is matched to an existing one first by **id**, then
by **name**. Ids survive a round trip between installations, so a test
exported from Acme's staging tenant and imported into its production tenant
updates the same test on the next import instead of creating a twin. Names
are not unique, so a file without ids matches whichever existing test
carries that name. **Import Mode** decides what a match means:

| Mode                              | Matched resource      | Unmatched resource |
|-----------------------------------|-----------------------|--------------------|
| **Create only (skip existing)**   | Skipped               | Created            |
| **Update existing**               | Updated from the file | Created            |
| **Overwrite all**                 | Updated from the file | Created            |

In this build **Overwrite all** and **Update existing** take the same
path for tests and rules. Settings have no mode: a section present in the
file is applied, a missing section makes no statement about those fields,
so an export written before a settings group existed still imports
unchanged. Imported settings pass through the same actions the tenant page
uses, so their validations apply.

**Results** lists created, updated, skipped and failed counts per type; a
resource that fails validation is counted and logged without stopping the
rest. Imported tests and rules are ordinary tests and rules afterwards — a
rule still has to be compiled where compiled matching is in use, and a mock
whose body arrived as a reference is stored like any other body.

Over the API the same two steps are `POST
/api/tenants/:tenant_id/import/validate` and `POST
/api/tenants/:tenant_id/import/apply` with the file and an `import_mode`
of `create_only`, `update_existing` or `overwrite_all`.

## Screenshots

![Import export](images/import-export-light.png#gh-light-mode-only)
![Import export](images/import-export-dark.png#gh-dark-mode-only)
