---
title: Import and export
section: Programmatic access
order: 60
summary: Move tests, pipelines and tenant settings between tenants and installations as YAML.
verified: "0.1.0"
---

Tests, pipelines and tenant settings can leave a tenant as YAML and be
loaded into another. The format is versioned (`format_version: 7`); a
file without the field is read as version 1, a newer one is refused with
"Unsupported format version N. This system supports up to version 7."
An older file is brought up to date as it is read, one version at a
time. From version 1, a [Script](plugin-script.md)
step written when scripts read the body as `body` and `content_type` gets
a first line that binds them from its side
(`local body, content_type = req.body, req.content_type`, `res.` on a
response step), so it imports running as it did. From version 2, a
pipeline's flat step list is split into its sections by each step's
direction. From version 3, every bare entry in the recording section's
ignored hosts, recorded hosts and large-payload domains gets its
`*.` twin beside it (`example.com` gains `*.example.com`), because a
bare entry now matches only that host. Single names such as `localhost`
are twinned too; IP addresses and entries with a port
(`localhost:9999`, which never matched a request before) get none. The
TLS skip list is imported as written. From version 4, a pipeline's On
receive and On send lists and its Continue Processing flag become its
`before`, `implementation` and `after` sections, by the rule the
upgrade applied to stored pipelines
([pipelines saved before the sections](pipelines.md#pipelines-saved-before-the-sections)),
with the host matched against the importing tenant's reverse sites; the
import's check names each pipeline it converted and the row it took.
Version 6 writes a pipeline step's settings as `configuration`, the
editor's word for them; a file that writes `settings`, as version 5 did,
still imports. A step that carries both imports its `configuration`, and
the import's check says so. Version 7 adds a pipeline's
[pipeline tests](pipelines.md#pipeline-tests) under `tests`; a pipeline
exported before has none, and its import leaves the pipeline's tests as
they are. A test exported before tests had a [**Host**](tests.md#the-test-editor)
carries no `host_pattern` and imports as any host.

A pipeline or test whose host was saved when the Host field took more is
rewritten on import, as the stored ones were: a `:port` becomes a Port
condition, a regular expression naming one host becomes that host, and a
`host` condition naming one host moves into the Host field. One that
cannot be rewritten (a wildcard pattern, a regular expression matching
several hosts, a `host` condition with another operator) is refused, with
the reason.

A pipeline file reads in the editor's order rather than alphabetically:
at every level what it is (id, description, type or plugin), then when
it runs (host pattern and conditions, a branch's `when`), then its
configuration, and last the steps it holds (`before`, `implementation`,
`after`, `on_error`; a choice's `branches` and `otherwise`). What a step's
`configuration` and the labels hold stays alphabetical. Two names
travel beside the ids they explain: a Call step's `pipeline_name` and a
[Request](pipelines.md#the-request-plugin) step's `proxy_user_name`, the
proxy user's display name. An import into a tenant that has no proxy user
with the exported id uses its one proxy user of that name that pipelines
may act as; with none or several, the step keeps the exported id and
fails until you pick its proxy user in the editor. An id the tenant has
is kept, even when that user may not act for pipelines.

What travels:

| Resource         | Included                                                                                              | Not included                                  |
|------------------|-------------------------------------------------------------------------------------------------------|-----------------------------------------------|
| Tests            | Id, name, type, description, priority, host pattern, enabled, labels, conditions, assertions, ignored diff patterns, similarity and URL-pattern configuration, request and response incl. bodies | Executions, staleness candidates, version history |
| Pipelines        | Id, name, description, host pattern, priority, enabled, labels, conditions, steps in `before`, `implementation`, `after` and `on_error` (each step's plugin and settings) | Compiled versions, executions                 |
| Tenant settings  | Every settings group: recording, protocol, ssl, rate limits, pool, masking, redaction, retention, storage, monitor, connection quota, testing, reverse proxy | The tenant's name and disabled flag           |

Nothing else is exported: no certificates or keys, no variables or auth
profiles, no proxy users or members, and no recorded traffic.

## Walkthrough: copy tests and pipelines to another tenant

1. In the source tenant press **Export All** on the tenant page's
   [Configuration](app:/tenants/{tenant}?tenants_tab=settings) tab, or
   **Export** on the [Tests](app:/tests) or
   [Pipelines](app:/pipelines) page for one kind only. You get a ZIP.
2. Switch to the target tenant — on another installation, sign in there
   — and open [**Import**](app:/import).
3. Drop the ZIP and validate it. Under **Include:** untick **Settings**
   unless the target should take the source's settings too.
4. Pick the [import mode](#choosing-an-import-mode): **Create only** for
   a first copy, **Update existing** to refresh a copy made earlier.
   Ids survive the trip, so a later import updates the same tests
   instead of creating twins.
5. **Apply Import** and read **Results**: each failed test, pipeline or
   settings group is listed there by name with its reason.
6. On a target with [release control](pipelines.md#releases) on, the
   imported pipelines are not live yet: put them in a release, try it
   with a preview token, then activate it. To carry a tested set rather
   than what happens to be saved, [move a release](#moving-a-release-to-another-environment)
   instead.
7. Recreate what does not travel: variables, auth profiles,
   certificates, proxy users and members. On a target that uses
   compiled matching, compile and activate a new version, since an
   imported pipeline or mock is not in the active one.

## Moving a release to another environment

A [release](pipelines.md#releases) moves as one file, so what you tested
in one environment is what goes live in the next.

1. On the source, under [**Releases**](app:/pipelines?pipelines_tab=releases),
   create a release from the pipelines you want and press **Export**. The
   file holds them at the revisions the release pinned, and not whatever
   was saved after. Their tests come along as they are now: tests have no
   revisions. A pipeline they call stays out of the file unless it is in
   the release; the release form warns you and can add it.
2. On the target, turn on release control. An import of a release file
   refuses without it, because the pipelines would go live as they are
   written.
3. Upload the file under **Import**. There is no mode to pick: the
   pipelines are written as they are in the file, a pipeline the target
   has by id or name is updated, and a new one is created. The preview
   warns about a Call whose pipeline is neither in the file nor on the
   target, and a Request step whose proxy user the target does not have.
   Those steps fail when they run, so import what they need first.
4. The release appears on the target as **Ready**, marked imported. Pick it
   under **Preview traffic gets**, make a **New token**, and try it on real
   traffic.
5. Press **Activate** when you are ready. A pipeline of the target's own
   that the file does not hold is left as it is.

If a pipeline in the file fails to import, the results say so and no
release is created; the pipelines that did import stay saved and not live.
Variables, certificates and the rest of what does not travel are the
target's own, as in any import.

## Exporting

Every export is a browser download authenticated by your session, and any
member of the tenant may take one; what a member who may not see
recorded values gets is described under
[a masked export](#a-masked-export):

| Where                                   | Button / URL                    | Produces                                     |
|-----------------------------------------|---------------------------------|----------------------------------------------|
| [Test Management](app:/tests) header    | **Export** (`/export/tests`)    | `tests-export.zip`: every test, plus the settings |
| [Pipelines page](app:/pipelines) header | **Export** (`/export/pipelines`) | `pipelines-export.zip`: every pipeline, plus the settings |
| [Tenant page](app:/tenants/{tenant}), [Configuration](app:/tenants/{tenant}?tenants_tab=settings) tab | **Export All** (`/export/all?tenant_id=<id>`) | `export-<tenant>.zip`: tests, pipelines and settings |
| Tenant page, Configuration tab          | **Export Settings** (`/export/settings?tenant_id=<id>`) | `settings.yaml`                    |
| `/export/tests/<id>`, `/export/pipelines/<id>` | no button                | One resource as `test-<name>.yaml` or `pipeline-<name>.yaml` |

### A masked export

A test stores recorded values, and an export follows
[who may see them](recording.md#who-sees-the-recorded-values). For a
member or key that may, the export is the stored test. For anyone else
every test in it is masked the way the screen masks it, and the file
says so at its top level, in a single test's YAML and in an archive's
`meta.yaml`:

```yaml
masked: true
mask_token: '**********'
```

A text body stored as a file is masked too; one that is stored
compressed and cannot be decompressed is left out of the archive, and
the test imports without that body. Binary bodies, pipelines and settings
are exported the same for everyone.

A masked file does not hold the values, so on import the mask token
means "keep what is stored", whoever imports it:

- A test the tenant already has keeps its stored value wherever the
  file holds the token, and takes everything else from the file. That
  is how to export, edit a name or an unmasked header, and import again
  without touching a secret.
- A test the tenant does not have cannot be created from a file that
  holds the token in it. The preview names it under "This file cannot be
  imported" and keeps **Apply Import** disabled, and the API refuses to
  apply the file, so nothing in it is imported until that test is taken
  out of the file or the file is exported by someone who may see the
  values.
- A body that was edited around a masked part is refused for that test.

To move tests with their recorded values to another tenant or
installation, export as someone who may see them.

### Exporting another tenant, or a single test or pipeline

Every URL takes `?tenant_id=` to export another tenant you belong to
(or any tenant, for a super admin with the `super_admin_bypass` gate);
without it the export is of the tenant you are switched to. A tenant you
may not act in sends you back to the [Tests page](app:/tests) with "You
do not have access to this tenant". The ZIP is laid out for reading and
for version control:

```
meta.yaml              format version, export time, source tenant, counts
settings.yaml
pipelines/<name>.yaml
tests/<type>s/<name>.yaml
bodies/<sha256>.bin
```

Names are lower-cased with punctuation replaced for the file names; when
two resources land on the same name the second gets a numbered suffix
(`foo_bar-2.yaml`). `settings.yaml` is in every ZIP, the tests-only and
pipelines-only ones included, and importing such a ZIP applies those
settings unless you untick them.

Bodies keep their bytes. A text body up to 64 KiB is inlined in the test's
YAML; a larger text body, and every binary body, is written to
`bodies/<sha256>.bin` and referenced from the YAML as
`body_ref: sha256:<hash>`. File-backed bodies are read from disk for this,
and file content that is not valid UTF-8 is treated as binary so it is never
inlined. A single-file YAML export therefore carries only inline bodies: a
test whose body was too large or binary exports with the reference and
imports without that body, so use the ZIP when large or binary bodies
matter.

Settings are grouped by the same field groups the tenant page shows, one
section each, so a file is readable next to the
[Configuration](app:/tenants/{tenant}?tenants_tab=settings) tab. Two
groups are split for readability — **ssl** out of protocol, **redaction**
out of masking — and rejoined on import.

The same exports are available to API keys under
`/api/tenants/:tenant_id/export`, `/tests/export`, `/tests/:id/export`,
`/pipelines/export`, `/pipelines/:id/export` and `/settings/export`
([API keys](api.md#api-keys)); a tenant the key's owner may not act in
answers `403` "You do not have access to this tenant".

## Importing

[**Import**](app:/import) on the [Test Management](app:/tests) and
[Pipelines page](app:/pipelines) headers opens `/import`, a three-step
page: **1. Upload**, **2. Preview**, **3. Results**. It imports into
your current tenant; the [tenant page's](app:/tenants/{tenant})
**Import** button links to it with `?tenant_id=` for another tenant. The
page opens for
whoever may open that tenant's page — an enabled member of any role, or a
super admin with the `super_admin_bypass` gate; anyone else is sent to
the Tests page with "You do not have access to this tenant" — but the
writes need the roles the resources demand, and a member who lacks them
sees the results as **Failed** counts. Pipelines need `tenant_admin`: for
anyone else the **Pipelines** checkbox of the Include row is unticked and
disabled, marked "(needs the tenant admin role)", and the rest of the
file imports without them. Tests need `test_admin` or `tenant_admin`:
for a Log Viewer the **Tests** checkbox is unticked and disabled, marked
"(needs the test admin role)". Over the JSON:API and MCP an import by a
key without the role counts each test as failed. Drop a `.yaml`, `.yml` or `.zip`
file, up to 50 MB; any other extension is refused with "Invalid file
type. Use .yaml, .yml, or .zip" when you validate it. A ZIP may hold at
most 10,000 entries and 100 MB uncompressed; both are read from the
archive's own directory before anything is unpacked. An archive is also
refused, with the entry's name, when an entry unpacks to more than the
directory says, is encrypted, uses a compression other than deflate, or
does not match its checksum. A YAML file is read up to 10 MB, and a YAML
entry inside a ZIP up to 1 MB. A single-file export carries its bodies
inline, so a test whose body takes the file past 10 MB has to travel in a
ZIP export, where a large body is a file of its own under `bodies/`.

**Validate & Preview** parses the file and shows four tiles — **New**,
**Changed** and **Unchanged** (**Skipped** under Create only) for tests
and pipelines together, and
**Settings**, 1 when the file carries a settings block — with a
**Changes** list showing the field-level diff of every update; an update
whose diff is empty counts as unchanged. The diff shows the value a
field has now beside the value it would get; for someone who may not see
the tenant's recorded values
([who that is](recording.md#who-sees-the-recorded-values)) the current
value of a masked field is shown as the mask token. The preview answers for the
**Import Mode** below it and is recomputed when you change it, because
the same file does different things per mode: under Create only every
matching record is skipped, whatever the file says about it, while under
Overwrite all the fields the file leaves unstated show as changes to
their default or to empty.
Settings are never diffed:
a settings block is applied whole. When nothing would change the
preview says "Everything is up to date. No changes needed."; under
Create only it says "Nothing to add", since the tenant already has
every test and pipeline in the file and that mode leaves them as they
are. A file that
cannot be imported — a test or pipeline without a `name`, a mock whose
status is not a final one (200 to 599) where the import would write it,
a pipeline
whose save would be refused (a step that reads a variable no step of
that pipeline writes, say), a single-file export whose `resource_type`
is not `test`, `pipeline` or `tenant_settings`, or a document that is
not a mapping at all — lists
its errors under "This file cannot be imported" and keeps **Apply
Import** disabled. **Include:** checkboxes for **Tests**, **Pipelines** and
**Settings** let you leave a group out. Nothing is written until you
apply.

### Exports from before pipelines

Pipelines replaced routing rules without a compatibility layer, so an
export written before that change cannot be imported: a single-file
export with `resource_type: routing_rule`, or a ZIP with a `rules/`
entry, is refused with "Routing rules were replaced by pipelines; this
export predates that change and cannot be imported." Recreate those
pipelines by hand, or import such a ZIP's tests and settings from a copy
with its `rules/` folder removed.

### Choosing an import mode

A resource in the file is matched to an existing one first by **id**, then
by **name**. Ids survive a round trip between installations, so a test
exported from Acme's staging tenant and imported into its production tenant
updates the same test on the next import instead of creating a twin. Names
are not unique, so a file without ids matches whichever existing test
carries that name; a created resource gets a new id. **Import Mode**
decides what a match means:

| Mode                              | Matched resource      | Unmatched resource |
|-----------------------------------|-----------------------|--------------------|
| **Create only (skip existing)**, the default | Skipped    | Created            |
| **Update existing**               | Updated from the file | Created            |
| **Overwrite all**                 | Updated from the file | Created            |

The two update modes differ in what they do with a field the file does
not mention. **Update existing** merges: only the fields the file states
are written, everything else keeps its current value, so a value cannot
be cleared this way. **Overwrite all** replaces: the record becomes the
file, so an unstated field goes back to its default or is cleared,
bodies included, and the file behind a cleared body
is reclaimed. Settings have no mode: a section present in the file is
applied through the same actions the tenant page uses, a missing section
makes no statement about those fields, so an export written before a
settings group existed still imports unchanged. A settings group the
actions refuse — a value out of range, or an importer without the
tenant-admin role — is skipped while the other groups still land. A
gated field (`rate_limiting`, `protocol_bridging`, `advanced_retention`,
`advanced_staleness`) that is not at its default is dropped when the
target installation lacks the feature, and the rest of its group still
lands; the drop is noted only in the server log, not under **Results**.

**Results** shows **Created**, **Updated**, **Skipped** and **Failed** for
tests and for pipelines, and for settings **Updated** and **Failed** counted
in groups (recording, protocol, rate limits and so on). Under each card
every failure is listed by name with its reason: a test or pipeline as
`<name>: <reason>`, a refused settings group as, say, "connection quota:
… must be greater than or equal to 1". A resource that fails validation
is listed without stopping the rest. Below the cards, **Go to Tests** and
**Go to Pipelines** appear for whichever kind the import created or
updated. Imported
tests and pipelines are ordinary tests and pipelines afterwards — a
pipeline still has to be compiled where compiled matching is in use, and
a mock whose body arrived as a reference is stored like any other body.
A step whose plugin is gated by a feature this installation lacks — a
Configuration step without `configuration_plugin` — is dropped on
import and the rest of the pipeline lands; the preview warns about each
one: `Pipeline "<name>": its configuration step will not be imported
because this installation is not licensed for it`. A step that
references [tenant variables](pipelines.md#tenant-variables-and-secrets)
is dropped the same way when the installation is not licensed for
variables. A pipeline travels with its references (`{{NAME}}`,
`{{secret.NAME}}`), never their values; the preview names each variable
the target tenant does not define (`Pipeline "<name>": references
{{NAME}}, which this tenant does not define`), and the step fails with
`unresolved_variable` until it is created there.

Over the API the same two steps are `POST
/api/tenants/:tenant_id/import/validate` and `POST
/api/tenants/:tenant_id/import/apply`, taking the file as a multipart
`file` field or its bytes in a JSON `data` field, and, for apply, an
`import_mode` of `create_only` (the default when omitted),
`update_existing` or `overwrite_all` — any other value answers `400`
"Unknown import_mode". Validate takes the same `import_mode`, and for
the same reason as the page: pass the mode you intend to apply, or the
preview describes `create_only`. The validate response carries the same
summary and changes as the preview plus `valid`, `mode` and `errors`,
with status 200
when the file is valid and 422, preview included, when it is not; an
unparseable file or an unsupported version answers 422 with `errors`
alone, and so does apply for a file the preview would refuse. Apply
returns the same counts as Results, each of `tests`, `pipelines` and
`settings` with its `errors` list. The Include checkboxes are the `include_tests`, `include_pipelines` and
`include_settings` fields, `true` or `false`, each `true` when omitted so
the default applies everything in the file; any other value answers
`400`.
