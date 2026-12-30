---
title: Import and export
section: Programmatic access
order: 60
summary: Move tests, pipelines, recipes, schemas, API definitions and tenant settings between tenants and installations as YAML.
verified: "0.9.0"
---

Tests, pipelines, [recipes](assistant.md#recipes), schemas, API
definitions and tenant settings leave a tenant as YAML and load
into another tenant or installation: with the export buttons on the
tenant, [Tests](app:/tests) and [Pipelines](app:/pipelines) pages and
the [**Import**](app:/import) page, or over the API with an API key.
This page covers what travels, how to export and import, what the import
modes do, and how the file format has changed.

What travels:

| Resource         | Included                                                                                              | Not included                                  |
|------------------|-------------------------------------------------------------------------------------------------------|-----------------------------------------------|
| Tests            | Id, name, type, description, priority, host pattern, enabled, labels, conditions, assertions, ignored diff patterns, similarity and URL-pattern configuration, request and response with bodies | Executions, staleness candidates, version history |
| Pipelines        | Id, name, description, host pattern, priority, enabled, labels, conditions, deadline, body limit and over-limit action, failure log level, parameters and context, the steps of `before`, `implementation`, `after` and `on_error` (each step's plugin and `configuration`), [pipeline tests](pipeline-tests.md), its [triggers](pipeline-triggers.md#import-export-and-releases) | Compiled versions, executions                 |
| Recipes          | Title, slug, description, category, labels, pipeline text, tests text, and whether it was stale with the reason; **Export all**, or the recipes ticked on the Export page | Id, the pipeline it was saved from, version history |
| Schemas          | Name, description, labels, format and text (YAML, as written) of each stored JSON Schema a Validate JSON step, a pipeline parameter, a test's `json_schema` assertion or another schema refers to as `registry:<name>` | Id, revision, version history |
| API definitions  | Name, description, labels, namespace, base path and OpenAPI document (its YAML text, as written) of each [API definition](api-definitions.md), and its hosts or its reverse site by name; its [releases](api-definitions.md#releases), each with its document, schemas and the library versions it took | Id, revision, the schema revisions it recorded, version history |
| Environments, variables, usage plans, trusted issuers, reverse sites, clients | Each by name (a trusted issuer by its issuer), naming what it refers to by name (see [What the files hold](#what-the-files-hold)); **Export all**, or the groups ticked on the Export page, the clients only for a tenant admin or developer and the trusted issuers and the clients' JWT subjects only for a tenant admin, the roles that may read them | Ids, a secret variable's value, a client's credentials, the auth profile an introspection issuer signs in with (named, not carried) |
| [Resource](resources.md) records | Every record of each resource the build hosts, by its id: its fields as the records show them; **Export all**, or **Resource records** ticked on the Export page, and only with the resources licence | The records' history |
| Tenant settings  | The groups recording, protocol, ssl, rate limits, pool, masking, redaction, retention, storage, monitor, store, triggers, async, connection quota, testing, tree views and reverse proxy, plus the assistant's [context](assistant.md#context-and-notes): your own texts (`assistant`), the parts turned off (`assistant_switches`), your migration guides (`assistant_guides`) and your notes per plugin (`assistant_plugin_notes`) | The tenant's name and disabled flag           |

Nothing else is exported: no certificates or keys, no auth profiles,
no members, no secret variable's value or client's credentials, and
no recorded traffic. Ids survive the trip, so a later import updates
the same tests and pipelines instead of creating twins. A recipe
travels without its id: it is matched by its slug, and a schema, an API
definition, an environment, a usage plan, a reverse site or a client by
its name, and a trusted issuer by its issuer.

## Walkthrough: copy tests and pipelines to another tenant

1. In the source tenant pick **Export all** in the **Actions** menu of
   the [tenant page](app:/tenants/{tenant}), or
   **Export** on the [Tests](app:/tests) or
   [Pipelines](app:/pipelines) page for one kind only, which opens the
   [Export page](#choosing-what-to-export) with every test or pipeline
   ticked: press **Download ZIP**. You get a ZIP.
2. Switch to the target tenant — on another installation, sign in there
   — and open [**Import**](app:/import).
3. Drop the ZIP and validate it. For an **Export all** ZIP, untick
   **Settings** under **Include:** unless the target should take the
   source's settings too.
4. Pick the [import mode](#choosing-an-import-mode): **Create only** for
   a first copy, **Update existing** to refresh an earlier copy.
5. Choose what to import (see [below](#choosing-what-to-import)).
6. **Apply Import** and read **Results**: each failed test, pipeline,
   settings group, environment, variable, reverse site or client is
   listed there by name with its reason.
7. On a target with [release control](pipelines.md#releases) on, the
   imported pipelines are not live yet: put them in a release, try it
   by [making it live in an environment](pipelines.md#releases) first
   (with the environments licence), then activate it. To carry a tested set rather
   than what happens to be saved,
   [move a release](#moving-a-release-to-another-environment) instead.
8. Recreate what does not travel: auth profiles, certificates and
   members, and the secret variables' values and clients'
   credentials, which an **Export all** ZIP leaves out. On a target that uses
   compiled matching, compile and activate a new version, since an
   imported pipeline or mock is not in the active one.

## Choosing what to import

The preview lets you leave parts of the file out before anything is
written. Everything starts ticked, and a tick always means "import
this": untick what you want to leave out or keep as it is.

- **Pipelines** are compared with what is saved on the target, under
  the mode you picked: the counts, what each host runs, and a card per
  pipeline the import creates or changes. Untick a card to leave that
  pipeline out. The cards stand in a tree, grouped as the
  [**Pipelines**](app:/pipelines) tree is by default (the **Tree views**
  setting, else the host); untick a group to leave every pipeline under
  it out, and tick it to import them all again. **List** shows the cards
  flat. Open a changed pipeline's card and untick single changes
  (a step, a setting, its host or match) to keep them as they are
  saved on the target; a step that opens a block and its **Close** tick
  together. A disabled pipeline the import writes has a card too,
  although it runs on no host; one the file turns off counts as
  **Turned off**. Under **Create only** only new pipelines are listed:
  the ones the target has are skipped whole. The preview notes a pipeline
  that calls one you left out.
- **Tests** the import creates or changes are listed with a tick each.
  An unticked test stays listed, marked **left out**, so you can tick it
  back in.
- **Recipes** the import creates or replaces are listed, a replaced
  one with what it changes. There is no tick per recipe: untick
  **Recipes** under **Include:** to leave them all out.
- **Resources** lists each [resource](resources.md) the file carries
  records for (`finance.currency`) with how many records the import
  creates, changes and leaves as they are (skips, under **Create only**).
  A resource this build does not host is marked **refused** with the
  reason, its records counted as skipped; the rest of the file still
  imports. There is no tick per resource: untick **Resources** under
  **Include:** to leave them all out.
- **API definitions** and **Schemas** the import creates or updates are
  listed with a tick each, an updated one with what it changes; a
  schema's name holds its namespace (`orders/Order`). One the import
  would refuse, such as a definition whose reverse site the target has
  not got, is listed as **refused** with the reason, so you can leave it
  out and import the rest. An unticked one stays listed, marked **left
  out**. A pipeline, API definition or test that
  refers to a schema you left out then needs the target to have it, or
  the preview refuses it; so does a pipeline whose Validate API step
  names a definition you left out. Untick **Schemas** or **API
  definitions** under **Include:** to leave them all out; the preview is
  read again and says what that refuses, as for one left out.
  A definition brings its releases: one whose version the target's
  definition has not got is added, marked imported; one it has is kept,
  and a warning says when the file's differs from it (a release never
  changes). The preview says how many releases are new for each
  definition. In an archive, its Active version comes along too, and is
  made active on the target once its release is there; if the target has
  no such release, its Active version stays as it is and the preview
  says so. A release file leaves the target's Active versions alone: the
  imported release records the API versions it uses itself.
  A [release file](#moving-a-release-to-another-environment)
  brings the definitions and schemas its pipelines refer to.
- **Settings** are listed by group, with each setting whose value
  differs from the target's, old and new. Untick a group to leave it out
  whole, or one setting to keep the target's value. A group that would
  change nothing is not written: **Results** count it as **Unchanged**.
- **Environments, variables, usage plans, trusted issuers, reverse
  sites and clients**, which only
  an **Export all** ZIP carries, each have a checkbox under **Include:**
  when the file carries any; untick one to leave that group out whole.
  There is no tick per entry: a group is imported whole, under the mode
  you picked. Each one the import creates or updates is listed under
  **Changes**, marked `create` or `update`, an updated one with what it
  changes, and counted in the tiles. Each is written with your own
  rights: one your role or the tenant's licence does not allow fails,
  and **Results** says so.
- **Request types**, **Requests and tasks**, **Alerts and Solved
  before**, **Alert rules** and **Specs** each have a checkbox
  under **Include:** when the file carries any; all five are in
  every **Export all** ZIP. **Requests and tasks** covers the
  [requests](requests.md) with their
  [conversations and documents](conversation.md) and their
  [tasks](work.md); **Alerts and Solved before** the
  [alerts](alerts.md) with their timelines and the Solved
  before entries, which you can take without the requests; **Alert
  rules** the watched rules' settings and your own rules; **Specs** the
  [specs](specs.md) with their scenarios, their links and the tests that
  prove them (see [Specs](#specs) below). Untick one to
  leave it out whole. The **Requests, tasks, alerts and specs** table of the
  preview counts each kind (request types,
  requests, tasks, conversation messages, documents, alerts, Solved
  before entries, alert rules, specs) as new, changed or skipped, the tiles
  count them too,
  and **Changes** lists each one the import creates or changes. Under
  **Create only** a request, task, message, document, alert, Solved
  before entry, rule setting or own rule the target
  already has is skipped. Under the other two modes it is compared with
  the file: one the file would change counts as changed and is brought
  up to the file, and what was changed on the target since is
  overwritten (see
  [Choosing an import mode](#choosing-an-import-mode)); one that is the
  same counts as unchanged. Of an alert or a Solved before entry the
  newer of the two wins; an ended alert is never reopened, and a checked
  entry does not go back to a draft. An alert takes the file's state,
  urgency, summary and who has it unless the target's ended or was last
  seen later, and an entry the file's sections and state unless the
  target's was checked or written later. Either way the alert gains the
  events of the file's timeline it lacks and the entry its uses,
  additions and history, and an event, use or addition written only on
  the target stays. An entry keeps its system when the file names none
  or one the target lacks. A watched rule's systems that differ become
  the file's: one the file does not list is removed. What of these an
  import writes follows
  [who runs it](#requests-tasks-messages-and-alerts). **Results** has a card for each
  kind with what was created, updated, left unchanged, skipped or
  refused, and why, and lists what came in without something it named.

The preview checks what is left: if a pipeline would be refused on save
after your ticks, the page says why. An import over the API takes the
whole file.

## Moving a release to another environment

A [release](pipelines.md#releases) moves as one file, so what you tested
in one environment is what goes live in the next.

1. On the source, under
   [**Releases**](app:/pipelines?pipelines_tab=releases), create a
   release from the pipelines you want and press **Export… → One YAML
   file**. The file
   holds them at the revisions the release pinned, with their tests as
   they were when the release was made. It also holds the
   [schemas](plugin-validate.md#stored-schemas) and
   [API definitions](api-definitions.md) they refer to, as the release
   pinned them: each schema a step or a parameter names, and the ones
   those name; each definition a step names, with its releases and the
   schemas its document names; and, for a reference with a version
   (`orders/Order@^1.4`), the definition that holds its namespace. Other
   schemas and definitions of the source stay out. A pipeline they call
   stays out of the file unless it is in the release; the release form
   warns you and offers **Add to this release**.
2. On the target, turn on release control. Without it the import of a
   release file is refused, because the pipelines would go live as they
   are written.
3. Upload the file under **Import**. There is no mode to pick: a
   pipeline the target has by id or name is updated, and a new one is
   created, and so are the schemas and API definitions, by name. Live
   traffic on the target keeps reading the ones its active release
   pinned until this release is activated. The release uses the API
   versions it used on the source: the preview lists them and marks one
   the target has no release of, which is left out (a pipeline whose
   step names that API then stops the release from being created).
   The preview warns about a Call whose pipeline is neither in
   the file nor on the target, a Request, Anypoint MQ or Amazon SQS step
   whose client the target does not have, and an access block that names a client the
   target does not have. Those steps fail when they run, and the block
   refuses that client, so import or create what they need first.
   Tick **Keep this environment's access** when access is set up apart in
   each environment: a pipeline the target has then keeps its own access
   settings (groups, clients, scopes), and only a new one takes the
   file's, so it never arrives open to anyone. A group or client the
   target does not have lets no one in until you change its access.
4. Choose what to import, as for [any file](#choosing-what-to-import),
   except that the pipelines are compared with what is live on the
   target, as a release comparison does. A card left out stays out of
   the release too, and an unticked change stays as it is live. The preview
   also notes a pipeline whose saved version on the target is neither
   what is live nor what the file holds, which the import writes over,
   and a pipeline that calls one you left out. The four tiles of a
   [plain file's preview](#the-preview) are not shown: the comparison's
   own counts, against what is live, say what activating the release
   changes. If what is left would be refused on save, nothing is
   written and the page says why. An import over the API takes the
   whole file.
5. When the pipelines reference
   [tenant variables](pipelines.md#tenant-variables-and-secrets) the
   target is missing, holds as the other kind, or holds with another
   value, **Next: Variables** opens the [Variables
   step](#the-variables-step) before anything is written. Fill in what
   you can, or **Skip and import**.
6. The release appears on the target as **Ready**, marked **imported**.
   If a variable it needs is still missing, the results say it is **not
   ready to activate** and name what is missing. To try it on real
   traffic first, make it live in an environment with **Make live in…**
   (with the environments licence; see
   [Releases](pipelines.md#releases)).
7. Press **Activate** when you are ready. It is refused while a variable
   the release needs is missing or of the other kind, and offers the
   same forms (see [Releases](pipelines.md#releases)). A pipeline of the
   target's own that the file does not hold is left as it is.

If a pipeline in the file fails to import, the results say so and no
release is created; the pipelines that did import stay saved and not
live.

### A release as a directory

**Export… → Directory, as a ZIP** writes the same release as a folder:
`release.yaml` with its name, version and note, one file per pipeline
under `pipelines/`, and the schemas, API definitions and step files it
carries in folders of their own. It holds no database ids, no export
time and no values for the variables it needs (only their names: the
values belong to each environment), and pipelines and clients go by
name, so the same release
always gives the same files and a change between two releases shows as
a change to the files of the pipelines it touched. That makes it the
form to keep in git.

`release.yaml` also says where the release came from: the installation
that wrote it and the release's version. An installation is named by
the `INSTALLATION_NAME` setting, else by its host name; set it where
releases move between machines. The imported release keeps that origin.

Import the ZIP as it is, or the folder with the
[command-line client](cli.md): `alternera releases export 1.4.0 --dir
release/` writes it, replacing only the release's own files there (it
refuses a folder that holds a `pipelines` folder but no `release.yaml`),
and `alternera import release/` brings it in as a ready release, the same
steps as for a single file. A file in one of the release's folders that
is not a release file, such as `pipelines/orders.yml`, stops the import
with its name, as does a `pipelines` folder beside the folder that holds
`release.yaml` instead of in it, and so does a `release.yaml` whose
`resource_type` is not `pipeline_release`, or any YAML file of the
release over 1 MB. Other files, such as a README, and the
files your system adds (`.DS_Store`, `__MACOSX`) are ignored.

## Exporting

Exporting needs the `developer` or `tenant_admin` role
([roles](members-and-clients.md#what-each-role-may-do)). A `log_viewer`
reads the tenant and exports nothing of it: the **Export** buttons are not
shown to them, and the pages, the API and the MCP tools refuse with
"Exporting needs the developer or tenant admin role" or `403`. That goes
for every file on this page, and for a [release](pipelines.md#releases), a
[resource's CSV](resources.md#importing-and-exporting-csv), a
[request as Markdown](requests.md#what-the-assistant-reads), an
[API definition](api-definitions.md)'s **Download** and the
[quantum readiness](quantum-readiness.md#export) inventory. A log viewer
can still save one recorded body or one attached file they are reading.

An export from the web application is a download authenticated by your
session. Someone who may not see recorded values gets
[a masked export](#a-masked-export).

### Choosing what to export

The [**Export**](app:/export) page lists what the tenant has and
exports what you tick, as one `export-<tenant>.zip` that
[**Import**](app:/import) reads. The **Export** buttons of the
[Pipelines page](app:/pipelines) and [Test Management](app:/tests) open
it with every pipeline or every test ticked; the tenant page's
**Actions** menu opens it with nothing ticked (**Choose what to export**).

- **Pipelines** and **Tests** stand in trees grouped as the Pipelines
  and Tests trees are by default (the **Tree views** settings, else the
  host). Tick a group to export everything under it;
  **List** shows them flat.
- A pipeline a ticked one calls (a **Call** or **For each** step) is
  exported with it, marked **called by** its callers, since the import
  points a call at the pipeline the file brings. Untick it to leave it
  out: the page warns that on import the call finds a pipeline of that
  name on the target, or nothing.
- **Tenant variables** lists the variables the exported pipelines use.
  The file names each one with its kind, so the import can offer to
  create what the target lacks; a plain variable's value comes along as
  a suggestion unless you untick **Include the values of plain
  variables**. A secret's value never leaves.
- **Recipes**, **Schemas**, **API definitions** and **Tenant settings**
  are ticked one by one, the settings by section. A section left out is one the import leaves as
  it is on the target; with none ticked the ZIP holds no
  `settings.yaml`.
- **Requests** are ticked one by one. A ticked [request](requests.md)
  brings its conversation, its documents, its [tasks](work.md) with
  their comments and recorded time, and its request type (the import
  refuses a request whose type the target lacks); the section names the
  types that come along. A pipeline the request links to, or one of its
  flows names, is ticked with it, marked **linked from** the request,
  and can be unticked.
- **Systems** and **People** are ticked one by one too. A ticked system
  brings its conversation, its documents and the tasks set on the
  system itself; a ticked person brings their conversation and
  documents. A task of a request travels with its request, not with the
  system the request names or the person it is given to, and a task on
  neither a request nor a system travels with **Other tasks** under
  **Everything else**. A person who has a part in a system you did not tick is
  exported as they are, and the page says so: the import refuses that
  person unless the target has a system of that key.
- **Specs** are ticked one by one as well. A ticked [spec](specs.md)
  brings its summary, its features, its scenarios, its links and the
  tests that prove its scenarios, each by name. What it links to does
  not come along: tick the systems, pipelines and API definitions
  yourself. The page names each one a ticked spec links to that is not
  exported, since the import leaves that link out unless the target has
  a system, pipeline or API definition of that key or name.
- **Everything else** holds what is exported by group, whole:
  **Environments**, **Variables** (a secret without its value),
  **Usage plans**, **Trusted issuers** (shown to a tenant admin),
  **Reverse sites**, **Clients** (without their credentials; shown to a
  tenant admin or developer), **Dismissed hosts**, **Resource
  records** (shown when the build hosts resources and the licence
  allows), **Request types** (every type, with every version), **Other tasks**
  (the tasks on neither a request nor a system),
  **Alerts and Solved before** and **Alert rules**. A group left out is
  one the import leaves as it is on the target.

**Tick everything** ticks all of the above, which exports what
**Export all** does.

Clients travel by name only (a Request, Anypoint MQ or Amazon SQS
step's client, an access block's users): the import matches them by name on the target. Auth
profiles are not exported.

### Every export

| Where                                   | Button / URL                    | Produces                                     |
|-----------------------------------------|---------------------------------|----------------------------------------------|
| [Export page](app:/export)              | **Download ZIP** (a form post to `/export/selection`) | `export-<tenant>.zip`: what you ticked, of everything the rows below can carry |
| `/export/tests`                         | no button                       | `tests-export.zip`: every test, no settings  |
| `/export/pipelines`                     | no button                       | `pipelines-export.zip`: every pipeline, no settings |
| [Tenant page](app:/tenants/{tenant}), **Actions** menu | **Export all** (`/export/all?tenant_id=<id>`) | `export-<tenant>.zip`: everything the table at the top of this page lists |
| Tenant page, **Actions** menu           | **Export settings** (`/export/settings?tenant_id=<id>`) | `settings.yaml`                    |
| `/export/tests/<id>`, `/export/pipelines/<id>` | no button                | One resource as `test-<name>.yaml` or `pipeline-<name>.yaml` |

Every URL takes `?tenant_id=` to export another tenant you belong to
(or any tenant, for a super admin with the `super_admin_bypass` gate);
without it the export is of the tenant you are switched to. A tenant you
may not act in sends you back to the [Tests page](app:/tests) with "You
do not have access to this tenant".

API keys reach the same exports, and more, under
`/api/tenants/:tenant_id` ([API keys](api.md#api-keys)); a tenant the
key's owner may not act in answers `403` "You do not have access to this
tenant", and so does a `log_viewer` key, with "Exporting needs the
developer or tenant admin role":

| Route | Answers |
|-------|---------|
| `GET /export`, `/tests/export`, `/pipelines/export`, `/settings/export` | Export all, every test, every pipeline, the settings |
| `GET /pipelines/:id/export`, and the same under `/tests`, `/recipes`, `/schemas`, `/api-definitions` and `/specs` | One record as YAML |
| `GET /requests/:id/export`, and the same under `/systems` and `/people` | One record as a ZIP, with its tasks, conversation and documents |
| `POST /export/selection` | The records you name, in one ZIP |

`:id` is the record's id or its name (a system's key and a recipe's slug
do too), percent-encoded where the name has a `/`. A name nothing has
answers `404`, and one that several records have `422` with their ids. A
request, system or person exported by itself does not bring the pipelines
or systems it names: the import finds those of that name in the target.

### Exporting a selection over the API

`POST /api/tenants/:tenant_id/export/selection` takes what the Export
page lets you tick, as JSON:

```json
{
  "pipelines": ["orders-to-erp"],
  "specs": ["Sales quotations"],
  "groups": ["environments", "variables"],
  "settings": ["masking"]
}
```

| Key | Takes |
|-----|-------|
| `pipelines`, `tests`, `recipes`, `schemas`, `api_definitions`, `specs`, `requests`, `systems`, `people` | Ids or names |
| `groups` | Groups exported whole: `environments`, `variables`, `usage_plans`, `trusted_issuers`, `reverse_sites`, `clients`, `dismissed_hosts`, `resources`, `request_types`, `other_tasks`, `alerts`, `alert_rules` |
| `settings` | Sections of the tenant's settings, or `true` for all of them |
| `linked_pipelines` | `false` leaves out the pipelines the chosen ones call and the chosen requests link to, which otherwise come along |
| `variable_values` | `false` leaves out the values of the plain variables the pipelines need |

Nothing asked for is left out in silence. A key, group or section that
does not exist, and an empty selection, answer `400`; a record that is
not found `404`; the clients `403` below Developer and the trusted
issuers `403` below Administrator.

### What the files hold

The ZIP is laid out for reading and for version control:

```
meta.yaml              format version, export time, source tenant, counts, requires
settings.yaml          Export all, or the settings sections you ticked
pipelines/<name>.yaml
recipes/<slug>.yaml    Export all, or the recipes you ticked
schemas/<name>.yaml    Export all, or the schemas you ticked
api_definitions/<name>.yaml  Export all, or the API definitions you ticked
tests/<type>s/<name>.yaml
environments/<name>.yaml       Export all, or the Environments group ticked
variables/<environment>__<key>.yaml  Export all, or the Variables group ticked; global__<key> for a global one
usage_plans/<name>.yaml        Export all, or the Usage plans group ticked
trusted_issuers/<name>.yaml    Export all, or the Trusted issuers group ticked
reverse_sites/<name>.yaml      Export all, or the Reverse sites group ticked
clients/<name>.yaml            Export all, or the Clients group ticked
systems/<key>.yaml             Export all, or the systems you ticked
dismissed_hosts/<host>.yaml    Export all, or the Dismissed hosts group ticked
people/<name>.yaml             Export all, or the people you ticked
request_types/<key>.yaml       Export all, the Request types group ticked, or the types of the requests you ticked; with every version
requests/<id>.yaml             Export all, or the requests you ticked
conversation_messages/<id>.yaml  Export all, or those of the requests, systems and people you ticked
conversation_files/<id>.yaml   Export all, or those of the requests, systems and people you ticked; a file's bytes as base64
work_tasks/<id>.yaml           Export all, or those of the requests and systems you ticked; a task with its recorded minutes
alerts/<id>.yaml               Export all, or the Alerts and Solved before group ticked; an alert with its timeline
alert_entries/<id>.yaml        Export all, or the Alerts and Solved before group ticked; a Solved before entry
alert_rules/<rule>.yaml        Export all, or the Alert rules group ticked; a watched rule's setting
specs/<name>.yaml              Export all, or the specs you ticked; a spec with its scenarios, links and proving tests
resources/<package>.<resource>.json  Export all, or the Resource records group ticked; one per resource, JSON
bodies/<sha256>.bin
files/<plugin>/<sha256>.<ext>   modules uploaded into the pipelines' steps
```

File names are lower-cased with punctuation replaced; when two
resources land on the same name the second gets a numbered suffix
(`foo_bar-2.yaml`). Only the **Export all** ZIP, or an Export page ZIP
with settings sections or recipes ticked, has `settings.yaml` and
`recipes/`, so importing a ZIP of tests or pipelines alone cannot touch
the target's settings or recipes. Every recipe goes, stale ones too. A
recipe holds no recorded value (one whose test holds a masked value is
refused when it is saved), so a masked export carries the same recipes.
A schema's file name writes the `/` of a namespace as `__`
(`orders/Order` is `schemas/orders__order.yaml`); the file keeps the
real name.

Bodies keep their bytes. A text body up to 64 KiB is inlined in the
test's YAML; a larger text body, and every binary body, is written to
`bodies/<sha256>.bin` and referenced as `body_ref: sha256:<hash>`.
File-backed bodies are read from disk, and file content that is not
valid UTF-8 is treated as binary. A single-file YAML export is
self-contained: a text body is inlined whatever its size, and a binary
body is inlined in base64, marked `body_encoding: base64`. Only a body
a [masked export](#a-masked-export) cannot mask travels as a
reference there, and imports without that body.

A module uploaded into a WebAssembly module step travels with the
pipeline, named by its digest: as `files/wasm_module/<sha256>.wasm` in
a ZIP, and in a single pipeline or release file as a `files` list at the
end, each entry the plugin, the `sha256:` digest and the bytes in
base64. The pipeline itself holds only the step's digest and file name,
as the [Text layout](pipelines.md) shows it. The `files` list is read
apart from the rest of the file, so the modules do not count against
the 10 MB limit on a YAML file; up to 100 MB of them travel in one
file. The assistant's single pipeline and release exports leave the
bytes out and name the modules they left out (its release export
carries them when asked to); **Export all**, the release download and
the API's release export carry them.

On import, each carried module must match its digest. The preview lists
the modules the pipelines use under **Uploaded modules**, saying which
are new to the tenant, and checks each new one as an upload into the
step would, without compiling it. A step whose module the tenant does
not have and the file does not carry is an error naming the step and
the digest. Apply then stores each new module as an upload would, just
before it writes the first pipeline that uses it: the same size limit,
compile, room in the tenant's share of module storage, uploads per
minute and switch. A module the tenant has already is taken as it is,
and a pipeline the import skips (one that exists, under **Create
only**) stores none. When a file brings more new modules than the
tenant may compile in a minute, each module past the limit is refused
and the pipelines that use it are not written; the results say so under
**Uploaded modules**. The modules stored so far stay, so importing the
file again a minute later finishes it.

A pipeline file reads in the editor's order: at every level what it is
(id, description, type or plugin), then when it runs (host pattern and
conditions, a branch's `when`), then its configuration, and last the
steps it holds (`before`, `implementation`, `after`, `on_error`; a
choice's `branches` and `otherwise`). A step's `configuration` and the
labels stay alphabetical. Names travel beside the ids they explain:
a Call step's `pipeline_name`, a [Request](plugin-request.md) step's
`client_name` and an access block's `access_client_names` (each
of its `access_clients` ids to its client's name);
[the import](#importing) uses them when the target lacks the id.

A release file, a single pipeline's file and the ZIP's `meta.yaml` carry
`requires` when the pipelines reference tenant variables: a `variables`
list (`name`, `kind` `plain` or `secret`, `used_in` as pipeline and step,
and `value` for a plain one the source tenant defines) and
`may_read_other_variables`, the steps that read variables by a name built
while they run. A disabled pipeline needs nothing and adds nothing.

The **Export all** ZIP also carries the tenant's environments,
variables, usage plans, trusted issuers, reverse sites and clients, each
naming what it refers to by name, never by id. A variable names its
environment; a reverse site
its hostnames, server certificate, usage plans, trusted issuers and
environment; a client its usage plan, reverse sites and environment, and
carries its JWT subjects (`jwt_subjects`, each the `issuer` of a trusted
issuer and a `subject`). A [usage plan](reverse-proxy.md) carries its
description, rate and quota. A trusted issuer carries its issuer, name,
kind, key set or introspection address, audiences and claims, and names
the usage plan of its unmapped clients and, for introspection, its auth
profile. **The auth profile itself does not travel**: it holds the
client secret the proxy signs in to the provider with, so the target
needs one of that name. A **secret variable
travels without its value**, and a **client without its
credentials**: no username, password, API key or client certificate.
An environment carries its place in the source tenant's order: the
import creates new environments in that order, after the target's own,
and an environment the target already has keeps its place. It carries
its [settings](variables-and-auth-profiles.md#environments) and what it
**Runs** (`source`) too, and its
[**Git branch**](variables-and-auth-profiles.md#git-repository), and an
update replaces the target environment's with them. Which release is
live in it, where it runs and whether a release arriving on its branch
goes live stay the target's. The built-in
[Saved](variables-and-auth-profiles.md#saved-and-live) environment
travels marked as built-in and meets the target's own Saved whatever
either is called: an update gives the target's the name it has in the
file, and it keeps its first place. Another environment that would take
the name of the target's Saved is refused; rename one of them first.

It also carries the records of every [resource](resources.md) the
build hosts, one JSON file per resource, `resources/finance.currency.json`
for the currencies of the `finance` package. The file holds
`format_version`, `"resource_type": "resource_records"`, `resource`
(the resource's name) and `records`, each record's fields and its `id`;
a decimal or a date is written as text (`"25.0"`, `"2026-01-01"`). A
resource with no records still gets its file, with an empty list.
Without the resources licence the ZIP carries no `resources/` files.

Settings are grouped by the field groups the tenant page shows, one
section each, so a file reads alongside the tenant page's
[settings groups](tenant-settings.md#settings-groups). **ssl**
is split out of protocol and **redaction** out of masking, and both are
rejoined on import.

### A masked export

A test stores recorded values, and an export follows
[who may see them](recording.md#who-sees-the-recorded-values). A member
or key that may gets the stored test. For anyone else every test is
masked the way the screen masks it, and the file says so at its top
level (a single test's YAML, or an archive's `meta.yaml`):

```yaml
masked: true
mask_token: '**********'
```

A text body stored as a file is masked too; one stored compressed that
cannot be decompressed is left out, and the test imports without that
body. Binary bodies, pipelines and settings are exported the same for
everyone.

On import the mask token means "keep what is stored", whoever imports
the file:

- A test the tenant already has keeps its stored value wherever the
  file holds the token, and takes everything else from the file. That
  is how to export, edit a name or an unmasked header, and import again
  without touching a secret.
- A test the tenant does not have cannot be created from a file that
  holds the token. The preview names it under "This file cannot be
  imported" and keeps **Apply Import** disabled, and the API refuses the
  file, until that test is taken out or the file is exported by someone
  who may see the values.
- A body that was edited around a masked part is refused for that test.

To move tests with their recorded values, export as someone who may see
them.

## Importing

[**Import**](app:/import) on the [Test Management](app:/tests) and
[Pipelines](app:/pipelines) headers opens `/import`, a three-step page:
**1. Upload**, **2. Preview**, **3. Results**. It imports into your
current tenant; **Import** in the **Actions** menu of the
[tenant page](app:/tenants/{tenant}) links to it with `?tenant_id=` for another tenant.

The page opens for whoever may open that tenant's page — an enabled
member of any role, or a super admin with the `super_admin_bypass` gate;
anyone else is sent to the Tests page with "You do not have access to
this tenant". The writes need the roles the resources demand:

- Pipelines need Developer or Administrator. For a Log Viewer the
  **Pipelines** checkbox of the **Include:** row is unticked and
  disabled, marked "(needs the developer role)", and the rest of the
  file imports without them. The Pipelines page shows its **Import**
  button only to those who may write pipelines.
- Tests need Developer or Administrator. For a Log Viewer the **Tests**
  checkbox is unticked and disabled, marked "(needs the developer
  role)".
- Recipes, schemas and API definitions need Developer or Administrator,
  as pipelines do: for a Log Viewer the **Recipes**, **Schemas** and
  **API definitions** checkboxes are unticked and disabled.
- Resource records need the Administrator role: for anyone else the
  **Resources** checkbox is unticked and disabled, marked "(needs the
  tenant admin role)".

#### Requests, tasks, messages and alerts

Anyone who can open the page can import these, and an import does what
its importer may do by hand:

- An **Administrator** restores. A new record comes in as the file has it,
  with its status, history and who did what, and one the target has is
  brought up to the file.
- **Anyone else** adds. A new record comes in as their own: a request of
  theirs, a draft or just submitted, with no assignee, yeses, builds or
  history; a task they added, with only their own recorded time and
  activity; an alert they raised; a Solved before entry they wrote and,
  when published, checked. Of a request, a task or a Solved before entry
  the target has, they change what they may edit on its page: what a
  request says and its plan, what a task says and its state, an entry's
  text, system and where it shows. A submitted request gets a new version
  in their name. Its history, status, yeses and what other people said stay
  as they are, and the preview says so. A record that differs only in
  those, one they may not edit, and any message, file or alert that differs
  is left as it is, counted as skipped, and the preview warns of it.
- Request types, and a request's plan and links, need Developer or
  Administrator; alert rules need Administrator. For anyone else they are
  left out with a warning.

A file can be written by hand, so nothing in it is taken as somebody's own
word. A message by someone other than the importer shows as **Recorded by**
the importer, a document as "(imported by …)" after its author, and a
request, a task, an alert and a Solved before entry say in their history
who imported them.

Over the API an import by a key without the test role counts each test
as failed; MCP's `import_apply` needs Developer or Administrator. Below
Developer, the preview leaves the file's clients out (with a warning), the
values of secret variables cannot be supplied (`secrets` is refused
with 403), and an import stores none of the module files the pipelines
carry, since it may not write the pipelines.

### The file

Drop a `.yaml`, `.yml` or `.zip` file of up to 50 MB; any other
extension is refused with "Invalid file type. Use .yaml, .yml, or .zip".
A ZIP may hold at most 10,000 entries and 100 MB uncompressed, both read
from the archive's directory before anything is unpacked. An archive is
also refused, naming the entry, when an entry unpacks to more than the
directory says, is encrypted, uses a compression other than deflate, or
fails its checksum. A YAML file is read up to 10 MB, and a YAML entry
inside a ZIP up to 1 MB, so a test whose inline body takes a
single-file export past 10 MB has to travel in a ZIP. The resource
records of a ZIP (its `resources/*.json` files) may hold 32 MB together,
and its YAML entries 50 MB together. An export that would break one of
these limits is refused with the reason, since it could not be imported
again.

### The preview

**Validate & Preview** parses the file and shows four tiles: **New**,
**Changed** and **Unchanged** (**Skipped** under Create only) for tests,
pipelines, recipes, schemas, API definitions and resource records
together, and **Settings**, the number of settings whose value the
import changes. Under them the pipelines are compared with what is
saved, the **Tests** list shows the field-level diff of every test
update, the current value beside the one it would get, and **Settings**
shows each setting whose value differs from the tenant's; an update
whose diff is empty counts as unchanged. For someone who may not see
the tenant's recorded values the current value of a masked field shows
as the mask token. Each of them has ticks to
[leave parts out](#choosing-what-to-import).

The preview answers for the **Import Mode** below it and is recomputed
when you change it: under Create only every matching record is skipped,
while under Overwrite all the fields the file leaves out show as changes
to their default or to empty. When nothing would change the preview says
"Everything is up to date. No changes needed.", or under Create only
"Nothing to add".

A file that cannot be imported lists its errors under "This file cannot
be imported" and keeps **Apply Import** disabled: a test or pipeline
without a `name`, a mock whose status is not a final one (200 to 599)
where the import would write it, a pipeline whose save would be refused
(a step that reads a variable no step of that pipeline writes, say), a
single-file export whose `resource_type` is not `test`, `pipeline`,
`recipe`, `schema`, `api_definition`, `spec`, `pipeline_release`,
`resource_records` or `tenant_settings` (one file taken out of a ZIP
imports on its own, as it would inside it), or a
document that is not a mapping. The **Include:** checkboxes for **Tests**, **Pipelines**,
**Settings**, **Recipes**, **Schemas**, **API definitions**,
**Resources**, **Environments**, **Variables in the file**, **Reverse
sites** and **Clients** leave a group out. **Variables in the file**
covers only the file's variables: the [Variables step](#the-variables-step)
still writes the values you enter there. Nothing is written until you apply.

Schemas are written first, before the tests and pipelines, so a
pipeline whose Validate JSON step refers to a schema in the same file
imports with it; the preview checks the pipeline against the file's
schema. A schema that refers to another is written after it. Schemas
that are all new to the target and refer to each other in a cycle
cannot be created in any order: the preview refuses them, each with
that reason. Create one of them on the target first (its body need not
refer to the others yet), then import again.

API definitions are written after the schemas their documents refer
to. A definition that refers to a schema neither the target nor the
file has is refused in the preview. One that follows a reverse site
names it by its name: the target must have a site of that name, or the
definition is refused with that reason; create the site first, then
import again.

The preview also warns about what the target cannot satisfy:

- A pipeline travels with its variable references (`{{NAME}}`,
  `{{secret.NAME}}`); what they need of the target is the [Variables
  step](#the-variables-step)'s, below.
- A Call step whose pipeline the target has under another id is pointed
  at the target's pipeline of that name. A Request, Anypoint MQ or
  Amazon SQS step whose client the target lacks by id takes the
  target's one client of that name
  that pipelines may act as; with none or several, the step keeps the
  exported id and fails until you pick its client in the editor. An
  id the tenant has is kept, even when that client may not act for
  pipelines.
- An access block's client that the target lacks by id becomes the
  target's one client of that name, so a block naming a system user
  such as `billing-service` lets in that environment's `billing-service`.
  With none or several of that name, the block keeps the exported id,
  which lets no client in, and the preview says so (`Pipeline "<name>"
  lets in client "<user>", who is not found here`).
- An [API definition](api-definitions.md)'s access (which groups and
  clients hold each scope) names its clients the same way: the file
  carries each one's name beside its id, and the import writes the
  target's client of that name. One the target has none of, or several,
  is left out of the scope's holders, and the preview says so (`API
  definition <name>: the client "<user>" that holds the scope "<scope>"
  is not found here and is left out`). Groups travel as their names.
- A pipeline from an older format that the import converted is named
  with the row it took ([format versions](#format-versions)).
- New recipes that would take the target past the 200 recipes a tenant
  may have are named: the ones past it fail to import.
- Two recipes in the file with one slug, which only an edited file
  holds, are named: the first imports and the others fail.

- A pipeline whose name, description, labels or new step ids break one
  of the target tenant's refusing [conventions](assistant.md#conventions)
  is not refused: it lands switched off (`Pipeline "<name>" breaks this
  tenant's conventions and lands disabled: <what the rule says>`), and
  the results list it under **Pipelines**. Switch it on once it is
  renamed, or after deciding the rule does not apply. A test whose name
  breaks one comes in as it is.

### The Variables step

A file records what its pipelines need from the environment: every
[tenant variable](pipelines.md#tenant-variables-and-secrets) their steps,
branch and catch conditions, and match conditions reference, with where
each is used. A plain variable carries its value where the file was
exported, as a suggestion; a secret carries only its name and kind, never
its value, and a [masked export](#a-masked-export) still carries the plain
values, which are configuration rather than recorded traffic. Keep a
token, a key or a URL with credentials in a secret variable, so that it
never leaves with a file.

When the pipelines need anything the target does not have as it is,
**Apply Import** reads **Next: Variables** and the step indicator gains a
**Variables** step:

- each **missing** variable is a field. A plain one is filled with the
  file's value, marked as the value in the source environment, for you
  to keep, change or clear; a secret one is empty. Saving creates the
  variable with what its field holds; an empty field leaves it missing;
- a variable the target holds as the **other kind** (`{{NAME}}` where it
  is a secret, or the reverse) counts as missing, since a reference of
  the wrong kind does not resolve. Filling it in makes it the kind the
  pipelines use, which every other use of the name follows;
- a plain variable whose value here **differs** from the file's shows both
  values and an **Update the value here** tick, unticked: the target's
  value stays unless you tick it. Secrets are never compared;
- a Script step that reads `tenant.var` or `tenant.secret` with a name
  built while it runs is listed under **May read other variables**: the
  list cannot hold what it reads, so check those by hand.

**Save variables and import** writes the variables, then the file;
**Skip and import** writes the file alone. Either way the import can
finish with variables left: the results list them, and a release lands
not ready to activate until they are defined. A single pipeline's file
and a ZIP get the same step; after them, nothing is gated, and the steps
that reference a missing variable fail with `unresolved_variable` until
it is created. Creating a variable needs the role that may write
variables (tenant admin or developer); one the import cannot write is
listed under the results with the reason.

### Choosing an import mode

A resource in the file is matched to an existing one first by **id**,
then by **name**. Ids survive a round trip between installations, so a
test exported from Acme's staging tenant and imported into its
production tenant updates the same test next time. Names are not
unique, so a file without ids matches whichever existing test carries
that name; a created resource gets a new id. **Import Mode** decides
what a match means:

| Mode                              | Matched resource      | Unmatched resource |
|-----------------------------------|-----------------------|--------------------|
| **Create only (skip existing)**, the default | Skipped    | Created            |
| **Update existing**               | Updated from the file | Created            |
| **Overwrite all**                 | Updated from the file | Created            |

The two update modes differ on a field the file does not mention.
**Update existing** merges: only the fields the file states are
written, so a value cannot be cleared this way. **Overwrite all**
replaces: the record becomes the file, so an unstated field goes back to
its default or is cleared, bodies included, and the file behind a
cleared body is reclaimed. Environments, variables, reverse sites and
clients are the exception: under either mode a field the file leaves
out keeps its value (see the API section below).

A pipeline's file lists its [pipeline tests](pipeline-tests.md) and its
[triggers](pipeline-triggers.md#import-export-and-releases), with an
empty list when it has none, and the two modes differ on one the target's
pipeline has that the file does not list. **Update existing** keeps it:
the tests and triggers the file names are written, the others stay.
**Overwrite all** removes it, so that the pipeline has the file's tests
and triggers and no others; an empty list removes them all. The preview
names each one first, as a warning ("Pipeline "Orders": Overwrite all
removes its trigger "nightly", which the file does not list"), and
nothing is removed from a pipeline the import does not write or whose
file has no `tests` or `triggers` list (one written before the lists
were always there, or a pipeline's text copied from the editor). A
trigger of another pipeline is never removed, and one the file lists
under another of its pipelines moves there: every trigger is written
before any is removed, and one the file names anywhere stays. A
release's import removes none of this: the tests it froze replace the
target's of the same names and the others stay (a pipeline it froze no
test of has no `tests` list), and its triggers are written when it is
activated. A `tests` list that cannot be read (an entry that is not a
test, or under **Update existing** a test without a name, which would
match nothing and add a copy each time) is not imported at all: the
pipeline keeps the tests it had and the results list it as failed with
the reason.

A [request](requests.md) with its tasks, conversation and documents is
a record of work, and the file carries all of it, so both update modes
treat it alike: one the target already has is brought up to the file when
an Administrator imports it, and as far as they may edit it when
[anyone else](#requests-tasks-messages-and-alerts) does.
The request's fields, answers, flows, plan and status are written from
the file, and its history, revisions and links are replaced by the
file's, so a change made on the target since the last import is
overwritten. The preview counts such a request under **Changed**; look
there before you import over work that went on in both places. A task
takes the file's fields and state, and gains the recorded time, activity
and comments of the file it lacks; a message or document takes the
file's text, name and bytes. A task also carries who added it (a member
of the target with that email, else nobody), the version of its request
it brings what was built up to, the coming change of its request it gets
ready for and the [alert](alerts.md) it is about; each names the
target's record when the target or the file has it, and a task the
target has keeps its own otherwise. The pipeline change a task was made
for does not travel: a revision's number counts the saves in the tenant
it was made in. A request carries which answers the assistant drafted,
when it was started, the saves folded into each of its changes, who made
each link, and the message an answer or a change was taken from, which
names the target's copy of that message once the conversation is
written. Nothing written on the target is deleted: a
task, message, document, comment or recorded time only the target has
stays. One that is the same as the file counts as unchanged. An imported
record gets a new id, so the next import finds it by what it is: a
request by its type, title and submission time, or by its type and
submission time when it was retitled since; a task by its title, what it
is on and when it was added; a message or document by what it is on, who
wrote it, when and its text or name. A draft that was never submitted
has no submission time and is found by its type and title alone, so
retitle one and the next import creates it again. Of several drafts with
one title each is found by when it was created, which an import keeps;
a draft of the file created at a time no draft on the target has is
created.

A test is found by its name. Tests may share a name (a recorded mock is
named by its address), so a file also carries when each test was created
and an imported test keeps that time: of several tests with one name, a
test of the file is the one on the target created at the same time. One
whose time no test on the target has takes the oldest test of its name
that no other test of the file took, and is created when there is none.
So importing the same file again changes nothing, and a file with one of
several tests of a name changes that one. Mocks of one priority are tried
in the order they were created in, on the target as on the source.

A request type is matched by its key. Its versions are never changed,
in any mode: a version of the file the target's type has not got, by
its fields, is added, and the file's requests use it. **Create only**
otherwise leaves a type the target has alone; the update modes also set
its name, description and current version from the file.

#### Specs

A [spec](specs.md) is matched by its name, whatever its case, and a
scenario by its text within its spec; no id travels. The file names
what a spec links to as the target knows it: a system by its key, a
pipeline and an API definition by name, and each test that proves a
scenario by its pipeline's name and its own. A spec's landscape travels
as a request's does: a flow names its systems by key and the pipeline
that runs it by name, and a data row is carried as written. The specs are written last,
so a system, pipeline, test or API definition the same file brings is
found.

- **Create only** creates the specs the target lacks and leaves one it
  has as it is.
- **Update existing** also brings a spec the target has up to the file:
  the spelling of its name, its summary, its version, each scenario of
  the file (its heading, its place, Given, When, Then, question) and a
  linked system's role. A value the file does not have is cleared, so a
  question answered on the source is cleared on the target. Scenarios,
  links and tests of the file that the target lacks are added. A flow
  of the file replaces the target's flow of that name and a data row
  the target's row of the same "what"; the others are added last. Nothing
  is removed: a feature, scenario, link or test only the target has
  stays, the target's own features after the file's and its own
  scenarios after the file's under each feature.
- **Overwrite all** makes the spec the file: it also removes the
  features, scenarios, links, flows and data rows the file does not
  list, and takes the tests the file does not list off its scenarios.

A [request that changes a spec](requests.md#a-request-that-changes-a-spec)
names the spec by name in its file, with the systems, flows and data rows
it started from. The import names the spec on the request once the specs
are written, and matches the request's flows and data rows to the spec's
rows on the target by name, so that building the request there changes
the same rows. When the target has no spec of that name (the spec was
left out of the import), the request is imported as one that changes no
spec, and the import's result says so for that request.

A link whose system, pipeline or API definition is neither on the target
nor in the file is left out, and so is a test whose pipeline is not
there, is not linked by the spec, or has no test of that name. A flow
that names a system the spec does not link once it is imported is left
out as well, and a flow whose pipeline is not there is imported as
planned. The spec
is still imported, and the preview names each one as a warning ("spec
"Sales quotations": its link to the system "erp" is left out: the system
is neither here nor in the file"); **Results** repeats them on the
**Specs** card. A spec that is the same as the file counts as
unchanged, so importing a file twice changes nothing the second time.

Writing a spec needs the tenant admin or the developer role, as on the
[Specs](app:/specs) page. For anyone else the specs are skipped: the
preview says "the specs are left out: writing them needs the tenant
admin or developer role" and counts them as skipped. Each change is
kept in the spec's history under your name.

An import that updates a pipeline replaces its tests. The scenarios
those tests prove keep their proof: the tests of the same names are
linked again, whether or not the file carries the spec. A test the
import removes, or one renamed in the file, no longer proves its
scenario.

A recipe is matched by its **slug** alone. Create only skips one the
target has; both update modes replace it whole with the file's, since a
recipe is one piece. Either way the recipe's test runs again on the
target, as a save runs it, and one whose test fails there is not
refused: it lands **stale**, with what failed, and stays out of the
assistant's search until its test passes again.

Settings have no mode. A section in the file is applied through the
same actions the tenant page uses; a missing section leaves those
fields alone, so an export written before a settings group existed
still imports. A group the actions refuse — a value out of range, or an
importer without the Administrator role — is skipped while the other
groups land. A field gated by a feature (`rate_limiting`,
`advanced_retention`, `advanced_staleness`, `masking_access`) that is not at its default is dropped when the target
lacks the feature, and the rest of its group lands; the drop is noted
only in the server log, not under **Results**.

The `assistant_switches` section lists every part of the assistant's
context the source turned off, so it is the whole set: importing it
turns those parts off here and turns back on any part that is off here
but not in the file. The preview lists each part that changes, **on** to
**off** or back, and a ticked one stays as it is here. A file without
the section leaves this tenant's switches alone. A name in the list that
is no part that can be turned off (a typo, `guide:core`) is named in the
preview's warnings, and the import then skips the whole section and
lists it as a failed settings group, while the rest of the file lands.

### The results

**Results** shows **Created**, **Updated**, **Unchanged**, **Skipped**
and **Failed** for tests and for pipelines, **Created**, **Replaced**,
**Unchanged**, **Skipped** and **Failed** for recipes,
**Created**, **Updated**, **Unchanged**, **Skipped** and **Failed** for
schemas, for API definitions, for each resource whose records the
file carries (each shown when the file carries any; a resource this
build does not host with its records skipped and the reason) and for
the environments, variables, usage plans, trusted issuers, reverse
sites, clients, systems and
dismissed hosts of an **Export all** ZIP (each shown when the import touched any, in orange
when any of its writes failed), and
**Updated**,
**Unchanged** and **Failed** settings groups. When the file's pipelines
carry [triggers](pipeline-triggers.md#import-export-and-releases), a
**Triggers** card counts them: **Created (switched off)**, **Updated**,
**Unchanged** and **Failed**. Below them, the variables
the [Variables step](#the-variables-step) created or updated, any it
could not write, and the ones still missing. A recipe that landed stale
is listed under **Recipes** with the reason; one past the tenant's 200 is
listed as failed. A test or pipeline the
import writes without changing anything counts as **Unchanged**, as the
preview said it would. Under each card every failure is listed by name with its reason:
a test or pipeline as `<name>: <reason>`, a refused settings group as,
say, "connection quota: … must be greater than or equal to 1". A
resource that fails is listed without stopping the rest. **Go to
Tests** and **Go to Pipelines** appear for whichever kind the import
created or updated. Imported tests and pipelines are ordinary ones
afterwards; a pipeline still has to be compiled where compiled matching
is in use.

### Importing over the API

The same two steps are `POST /api/tenants/:tenant_id/import/validate`
and `POST /api/tenants/:tenant_id/import/apply`. Both take:

- the file as a multipart `file` field, or its bytes in a JSON `data`
  field;
- `import_mode`: `create_only` (the default), `update_existing` or
  `overwrite_all`; any other value answers `400` "Unknown import_mode".
  Pass the mode you intend to apply to validate too, or the preview
  describes `create_only`.

Validate answers the preview's summary and changes plus `valid`, `mode`
and `errors`: `200` when the file is valid, `422` with the preview when
it is not. An unparseable file or an unsupported version answers `422`
with `errors` alone, and so does apply for a file the preview would
refuse.

Apply answers the counts of **Results**: `tests`, `pipelines`,
`settings`, `recipes`, `schemas` and `api_definitions`, each with its
`errors` list. `recipes` also has `landed_stale`, one
`<title>: <reason>` line per recipe that landed stale, and counts a
replace as `updated`. The preview's summary counts recipes as `create`,
`replace` and `skip`, and schemas and API definitions as `create`,
`update` and `skip`.

Both routes take the options that leave parts of the file out:

| Option | What it leaves out |
|--------|--------------------|
| `include_tests`, `include_pipelines`, `include_settings`, `include_recipes`, `include_schemas`, `include_api_definitions`, `include_environments`, `include_variables`, `include_usage_plans`, `include_trusted_issuers`, `include_reverse_sites`, `include_clients`, `include_systems`, `include_dismissed_hosts`, `include_people`, `include_request_types`, `include_specs` | That group, as the **Include:** checkboxes do |
| `include_work` | The requests, tasks and conversations, as unticking **Requests and tasks** does |
| `include_resources` | Every resource record, as unticking **Resources** does |
| `include_alerts`, `include_alert_rules` | The alerts with the Solved before entries, and the alert rules, as unticking **Alerts and Solved before** and **Alert rules** does |
| `leave_out_schemas`, `leave_out_api_definitions` | Single schemas and API definitions, as the pick lists' unticked ones: each a list of the file's names |

- An `include_*` option is `true` or `false`, and `true` when omitted;
  any other value answers `400`, and so does an `include_*` name that is
  none of these.
- `GET /api/tenants/:tenant_id/import/groups` lists the groups (each
  `include_<group>`) and the import modes.
- MCP's `import_validate` and `import_apply` take the groups to leave out
  as one list, `leave_out_groups: ["tests", "settings"]`, and
  `leave_out_schemas` and `leave_out_api_definitions` as here.
- A group left out is not checked or counted on validate (the pipelines
  are still listed), so one the target would refuse does not make the
  rest invalid.
- A multipart upload repeats a `leave_out_*` field
  (`leave_out_schemas[]=shop/Order`), sends the list as JSON text
  (`["shop/Order"]`) or sends one name as it is. Left out, or `null`,
  it leaves nothing out, and anything else answers `400`.
- The preview still lists an entry left out, marked `left_out`.

The preview's `variables` lists each tenant variable the pipelines
reference with its `status` (`present`, `differs`, `missing` or
`wrong_kind`), the file's `suggestion` for a plain one and its `current`
value here, and `unseen_variables` the steps that may read others. Apply
takes `variables`, as the [Variables step](#the-variables-step) fills
them in: `{"NAME": {"value": "...", "update": "true"}}`, `update` only
for a differing plain one, an empty `value` leaving the item; MCP's
`import_apply` takes it too. Apply answers what it wrote under
`variables` (`created`, `updated`, `failed`) and what is still missing
under `variables_left`.

The environments, variables, usage plans, trusted issuers, reverse
sites and clients of an
**Export all** ZIP are matched by name (a variable by its environment
and key, a client by its display name, a trusted issuer by its
`issuer`): created when the tenant has
none, skipped under `create_only` when it has one, **Unchanged** when it
holds what the file says and written otherwise. Only the fields a file
states are compared and written, so a field it leaves out keeps its
value, and one it states as `null` (or as an empty list) is cleared. An
export states every field, the cleared ones as `null` or `[]`, so a
group you emptied or a usage plan you took off a site is emptied or
taken off in the target too, and `update_existing` and `overwrite_all`
write the same here. Three fields belong to the installation and say
nothing when empty: a site's `server_certificate`, a trusted issuer's
`introspection_auth_profile` and an environment's `git_branch` are left
out of the export when the record has none, and a `null` for one of
them in a file keeps the target's value, so a site without a
certificate in Dev does not take Prod's away. A server certificate, usage plan, trusted issuer,
auth profile, reverse site or environment that a record names and the
target has not got (the file's own plans, issuers, sites and
environments count as there) is never written, with a warning in the preview and in apply's
`warnings` for the group: an update keeps what the target's record has
(a list with a name missing is kept whole), and a new record is created
without it. Certificates and auth profiles do not travel,
so set them in the target once; later imports leave them. A trusted
issuer checked by introspection cannot exist without its auth profile:
one the import would create in a target with no auth profile of that
name is left out, with a warning in the preview and a failure in the
results, and the sites that name it arrive without it. Add the auth
profile and import again. A client's `jwt_subjects` are written as its
other lists are: an update makes the target client's subjects those of
the file, and a file that leaves the key out leaves them alone. A
subject that moves from one client of the file to another moves; one
whose issuer the target has not got, or that belongs in the target to
another client whose document does not give it up (it lists the subject
still, leaves `jwt_subjects` out, or is skipped under `create_only`), is
not taken, with a warning (an update then keeps the client's subjects
as they are, a new client gets the others). The subjects of the file's
clients are written together or not at all. A site
document without `hostnames` updates a site and keeps its hostnames; a
new site needs them. A sign-in method the build does not know is left
out with a warning. Records the file does not name are
left alone. A variable that leaves out `secret` stays what it is; one
stored as a secret and made plain (`"secret": false`) needs its plain
`value`, or the preview refuses it. Hostnames belong to one site in the
whole installation: a site whose hostname another site holds, in this
tenant or another, is an error in the preview, unless that other site
is in the same file and gives the hostname up. The import then writes
the site giving it up first. Two sites swapping hostnames have no such
order and are refused; move them in two imports, through a temporary
hostname. The preview's summary
counts them as `environments`, `tenant_variables`, `usage_plans`,
`trusted_issuers`, `reverse_sites` and
`clients` (`create`, `update`, `skip`), and apply's results the
same, with `created`, `updated`, `unchanged`, `skipped`, `failed` and
`errors`. `include_environments`, `include_variables`,
`include_usage_plans`, `include_trusted_issuers`,
`include_reverse_sites` and `include_clients` leave a group out. Each
is written with your own rights: environments, usage plans, trusted
issuers and reverse sites take a tenant admin.

A [system](systems.md) is matched by its key and a dismissed host by
the host, the same way. A system's endpoints travel inside it, each with
the name of its environment (none for every environment), and an update
makes the target system's endpoints those of the file: it removes the
ones the file does not list and adds the ones it lacks. An endpoint
that another system of the target already holds is refused, as it is
when saved by hand. A system's clients and sites travel by name and are
found by name in the target, including those the same file brings; one
the target has not got is left out with a warning, and a file without
them leaves the target system's as they are. The summary counts them as `systems` and
`dismissed_hosts`; `include_systems` and `include_dismissed_hosts` leave
a group out.

A [person](people.md) is matched by name. The part they play in a
system names the system by its key, and one the target does not have
is left out with a warning; who stands in for them names another person,
in the file or already in the target, and one who is in neither leaves
the target person's stand-in as it is, with a warning. An update makes the target person's parts
those of the file. The summary counts them as `people`;
`include_people` leaves them out.

A [request](requests.md) type is matched by its key, then by the shipped
form it is a copy of, so a target that already has its own copy of a
shipped form gets that copy updated whatever its key there, and the
file's requests of that type land on it. A version is never changed,
since requests are pinned to its fields. Each version the file lists is
matched to a version of the target's type by its fields and by which of
them change the decision, whatever its number. One the target's type has
not got is added, in every mode, `create_only` included: under the
file's number when the type has no version of that number, else under
the next number after its highest, with the note "Imported: version N in
the file"; the preview's warnings say so ("request type request: version
1 of the file differs from version 1 here and is added as version 2").
Two tenants whose version 1 differs therefore both keep theirs, and
importing the same file again adds nothing. Under `create_only` a type
the target has keeps its name, description, current version and archived
state; under the other modes it takes the file's, its current version
being the target's version the file's current one was matched to. A
request is pinned to the target's version that holds the fields it was
filled in against, and keeps its answers, status, submission time and
history; its requester,
assignee and the people in its history are named by email, and one who
is not a member of the target is left out. An answer or a link that names
a pipeline, API definition, system, environment, site or client names
the target's record of that name, or keeps its name and shows as
removed. A request the target already has (the same id, else the same
type, title and submission time, else the same type and submission time
when exactly one request has them) is left as it is under `create_only`.
Under `update_existing` and `overwrite_all` it is rewritten from the
file when it differs: its fields, and its history, revisions and links,
which are replaced by the file's. Its tasks, messages and documents
follow the same modes: one the target has takes the file's fields (a
task also gains the recorded time, activity and comments it lacks), and
one only the target has is left alone. The summary counts what is
rewritten as `update`, the results as `updated`. The summary counts
them as `request_types` and `requests`; `include_request_types` leaves
the types out, and `include_work` the requests with their tasks and
conversations. `include_alerts` leaves out the alerts and the Solved
before entries (`alerts` and `alert_entries` in the summary), and
`include_alert_rules` the alert rules (`alert_rules`), which are written
only for a tenant admin's key and counted as `skipped` for another.
`include_specs` leaves out the specs (`specs` in the summary and the
results, the results with their `warnings`), which are written only for
a tenant admin's or a developer's key and counted as `skipped` for
another.

Writing an environment needs the `environments` licence. On a target
without it, each environment the import would create or update counts
as `failed` under `environments`, with the reason in `errors`, and the
rest of the file still lands; the page's **Results** lists them on the
**Environments** card.

The [resource](resources.md) records of an **Export all** ZIP are
written after those, a resource that others refer to before the ones
that refer to it, and a unit of measure after the base unit it names,
whatever order the file lists them in. A record is matched by its `id`,
then by its lookup key (a currency's code), and counted as the groups
above are: created, skipped under `create_only`, **Unchanged** when it
holds the values the file states, updated otherwise. A new record keeps
the file's `id` unless that id is taken in this installation, as it is
when you copy into another tenant of the same one; it then gets a new
id, and the file's records that refer to it follow. A record that
refers to one neither here nor in the file fails with that reason, and
the rest still land. The preview's summary and apply's results hold
them under `resources`, one entry per resource by its name
(`"finance.currency"`), the summary with `create`, `update` and `skip`,
the results with `created`, `updated`, `unchanged`, `skipped`, `failed`
and `errors`. A file for a resource this build does not have is skipped
with "package `finance` is not in this build": its records count as
`skipped`, and the preview lists it as refused, with a warning, without
refusing the rest of the file. Without the resources licence every
resource file is skipped the same way, the reason saying the feature is
not licensed. Cached lookups of each imported resource are dropped, so
pipelines read the new values at once. `include_resources`, `true` or
`false` and `true` when omitted, leaves them all out, as unticking
**Resources** on the import page does; MCP's `import_apply` takes it
too, and MCP's `export_all` writes everything **Export all** does, the
records and the environments, variables, sites and clients included.
A resource file that is not valid JSON is an error in the preview naming
the file, and nothing is imported until it is fixed or removed.

`secrets` holds the values of the file's secret variables, which an
export never carries: `{"KEY": "value", "staging/KEY": "value"}`, a
global variable by its key and another by `<environment>/<key>`, as a
JSON object or JSON text; a value that is not text is refused with a
400 naming the variable. Validating with `secrets` needs a key whose role
is Developer or Administrator, since the preview tells whether a value
equals the stored one; a Log Viewer's is answered `403`. The preview's `secrets` lists each secret the
file names with `stored` (the tenant has it) and `supplied`. A variable
the tenant has keeps its stored value when none is sent, and one sent
equal to the stored value is **Unchanged**; a new one without a value is a warning in the preview and a failure in the
results. A reverse site, client or trusted issuer naming a certificate,
usage plan, issuer, auth profile, site or environment the tenant lacks
and the file does not bring is written without it, and the preview
says so. A client created by an import gets a new username and,
for password sign-in, a new password; read them on the
[**Clients**](app:/tenants/{tenant}?tenants_tab=clients) page.

## Format versions

A file carries `format_version: 30`. A file without the field is read as
version 1, and a newer one is refused with "Unsupported format version
N. This system supports up to version 30. Please upgrade." An older file
is brought up to date as it is read, one version at a time:

- From version 1, a [Script](plugin-script.md) step written when scripts
  read the body as `body` and `content_type` gets a first line that
  binds them (`local body, content_type = req.body, req.content_type`,
  `res.` on a response step), so it runs as it did.
- From version 2, a pipeline's flat step list is split into its sections
  by each step's direction.
- From version 3, every bare entry in the recording section's ignored
  hosts, recorded hosts and large-payload domains gets its `*.` twin
  (`example.com` gains `*.example.com`), because a bare entry now
  matches only that host. Single names such as `localhost` are twinned
  too; IP addresses and entries with a port (`localhost:9999`, which
  never matched a request before) are not. The TLS skip list is
  imported as written.
- From version 4, a pipeline's On receive and On send lists and its
  Continue Processing flag become its `before`, `implementation` and
  `after` sections, by the rule the upgrade applied to stored pipelines
  ([pipelines saved before the sections](pipelines.md#pipelines-saved-before-the-sections)),
  with the host matched against the importing tenant's reverse sites;
  the preview names each converted pipeline and the row it took.
- Version 6 writes a step's settings as `configuration`, the editor's
  word for them; a file that writes `settings`, as version 5 did, still
  imports. A step that carries both imports its `configuration`, and the
  preview says so.
- Version 7 adds a pipeline's [pipeline tests](pipeline-tests.md)
  under `tests`; importing a pipeline exported before leaves its tests as
  they are.
- Version 8 adds the tenant's [recipes](assistant.md#recipes) to the
  **Export all** ZIP, under `recipes/`. A file of an older version
  imports no recipe.
- Version 9 adds the `assistant` settings section, your own texts for
  the assistant's [context](assistant.md#context-and-notes).
- Version 10 adds the `assistant_switches` settings section, the parts
  of that context turned off. A file of an older version leaves them as
  they are.
- Version 11 adds the settings section `assistant_guides`: the tenant's
  own [migration guides](assistant.md#migration-guides), by slug. An
  import replaces a guide of the same slug and leaves the tenant's
  others as they are.
- Version 12 adds the settings section `assistant_plugin_notes`: the
  tenant's [notes on each plugin](assistant.md#context-and-notes), by
  plugin id. The preview lists each note that differs here, any of them
  can be ticked to stay as it is, and an import replaces the note on the
  same plugin and leaves the tenant's others as they are. A note longer
  than the room the plugin's topic leaves here is refused, and none of
  the section is written. A pipeline release carries no notes: they are
  the tenant's, not a pipeline's.
- Version 13 adds the tenant's schemas, under `schemas/`: an import
  creates a schema the target lacks, updates one whose description or
  body differs (a changed body counts a new revision there; the file's
  revision is not read) and leaves one that matches **Unchanged**. A
  file of an older version imports no schema. A pipeline release carries
  no schemas.
- Version 14 adds the tenant's API definitions, under
  `api_definitions/`, matched by name as schemas are. A file of an
  older version imports none. A pipeline release carries none.
- Version 15 adds an API definition's examples, and those each of its
  releases holds.
- Version 16 adds the modules uploaded into the pipelines' steps, under
  `files/` or in a `files` list. A file of an older version carries none:
  a step's module must then be stored in the target tenant already.
- Version 17 adds the tenant's environments, variables, reverse sites
  and clients to the **Export all** ZIP. A file of an older version
  imports none of them.
- Version 18 adds the [resource](resources.md) records to the **Export
  all** ZIP, under `resources/`. A file of an older version carries none
  and needs no change.
- Version 19 adds the tenant's [systems](systems.md), with their
  endpoints, and its dismissed hosts to the **Export all** ZIP, under
  `systems/` and `dismissed_hosts/`. A file of an older version carries
  none and needs no change.
- Version 20 names proxy users and callers clients. Nothing is
  converted: see [exports from before clients](#exports-from-before-clients).
- Version 21 adds the tenant's [people](people.md), with the part each
  plays in each system, to the **Export all** ZIP, under `people/`. A
  file of an older version carries none and needs no change.
- Version 22 adds the [request](requests.md) types, with every version, to
  the **Export all** ZIP under `intake_types/`, and the requests under
  `intakes/` (both renamed in version 27) when the export asks for them, with their description, the
  text they were started from, their systems by key, their flows (each with the pipeline that runs it,
  by name) and the data that moves. A file of an older version
  carries none and needs no change.
- Version 23 adds, with the requests, the
  [conversation and documents](conversation.md) of requests, systems and
  people under `conversation_messages/` and `conversation_files/`. Each
  lands on the request, system or person it names; one whose subject is
  in neither the tenant nor the file is left out with a warning. A file
  of an older version carries none and needs no change.
- Version 24 adds, with the requests, the [tasks](work.md) under
  `work_tasks/`, each with where it comes from (a request, or a system by
  key), who does it (a user by email, a person by name, or the
  assistant) and the minutes people recorded; and each request carries
  the builder's section checks, estimate, analysis and plan, a hand-over message
  written but not sent yet, and the owners' yeses by system key. The
  assistant's time is not carried: it is read from its conversation,
  which an export does not hold. A file of an older
  version carries none and needs no change.
- Version 25 adds the settings of the watched rules under
  `alert_rules/` (whether each is on and its threshold) and, with the
  requests, the [alerts](alerts.md) under `alerts/`, each with its timeline, its
  urgency, its system by key and who has it (a user by email). A system
  a watched rule is switched off for stays switched off. An alert keeps its
  number unless the tenant already has one with it; then it takes the
  next. One whose system is in neither the tenant nor the file is left
  out with a warning. With the alerts come the Solved before entries
  under `alert_entries/`, each with its sections, state, uses and
  history, its system by key and the alert it was drafted from. An entry
  keeps its number unless taken, as an alert does; one the tenant
  already has (the same system and title) follows the import mode, and one
  whose system is nowhere comes in with no system and a warning. A file
  of an older version carries none and needs no change. Your own alert
  rules come under `alert_rules/` too, each with the environment it
  watches by name (none for Live): one whose environment the tenant does
  not have is refused, and a rule of the same name is the same rule only
  when it watches the same environment; a rule on a system the tenant
  does not have is refused too, and the preview says so. What a rule or an alert names
  that is not a system goes by name as well: the pipeline, API or client
  an own rule's calls go to or come from, the pipeline whose calls alone
  it counts, the pipeline, API or client an alert is about, and the
  people a rule also tells. The target's of that name takes its place.
  An own rule on a pipeline, API or client the target lacks is refused,
  since it would count nothing; a pipeline whose calls it counts that is
  missing is left out, so that the rule counts every pipeline's; an
  alert keeps the name of a missing one and links to nothing; a person
  the target lacks is left out. Each is said in a warning. A file that
  does not list the people a rule also tells (one written before this)
  leaves the target's list alone. An alert raised by one of your own
  rules names the target's rule of that name. Who has an alert, and who
  wrote or checked an entry, is a member of the target with that email,
  or nobody, with a warning.
- Version 26 adds a request's [changes](requests.md#when-a-request-changes):
  every change and coming change (who, when, where it came from, each
  answer before and after), the version its latest build stamped, how
  far the request had got when each linked object was built, and on a
  request type's versions what changes the decision. A file of an older
  version carries none: its statuses "needs_information" and "done"
  import as Submitted and Built, and a built request as version 1.
- Version 27 names the requests' folder `requests/` and their types'
  `request_types/`, `intakes/` and `intake_types/` before. A file of an
  older version is read under its old names and needs no change.
- Version 28 adds the tenant's usage plans and trusted issuers to the
  **Export all** ZIP, under `usage_plans/` and `trusted_issuers/`, and a
  client's JWT subjects to its document. A file of an older version
  carries none: the target's plans, issuers and subjects stay as they
  are, and a site or client naming a plan or issuer the target lacks
  arrives without it.
- Version 29 adds the tenant's [specs](specs.md) under `specs/`, each
  with its scenarios, its links and the tests that prove its scenarios,
  by name. A file of an older version carries none: the target's specs
  stay as they are.
- Version 30 carries a request's [scenario changes](requests.md#features),
  the scenarios it adds to, rewords in and removes from its spec, in
  place of its checks, and a spec's `features` where version 29 said
  `headings`. A version 29 file still imports: each of a request's
  checks becomes a scenario the request adds, not placed under a feature
  yet, and a spec's headings become its features. A request's builder's
  checks of its sections are `section_checks` where version 29 said
  `review`, and a request says whether its requester asked for an
  estimate before the build (`estimate_wanted`; a file without it asks
  for none).

A test exported before tests had a [**Host**](tests.md#the-test-editor)
carries no `host_pattern` and imports as any host. A pipeline or test
whose host was saved when the Host field took more is rewritten on
import, as the stored ones were: a `:port` becomes a Port condition, a
regular expression naming one host becomes that host, and a `host`
condition naming one host moves into the Host field. One that cannot be
rewritten (a wildcard pattern, a regular expression matching several
hosts, a `host` condition with another operator) is refused, with the
reason.

### Exports from before pipelines

Pipelines replaced routing rules without a compatibility layer, so an
export written before that change cannot be imported: a single-file
export with `resource_type: routing_rule`, or a ZIP with a `rules/`
entry, is refused with "Routing rules were replaced by pipelines; this
export predates that change and cannot be imported." Recreate those
pipelines by hand, or import such a ZIP's tests and settings from a
copy with its `rules/` folder removed.

### Exports from before clients

Version 20 renamed proxy users and callers to clients, in the ZIP's
folder (`clients/`, once `proxy_users/`) and in what a pipeline or test
says: a step's client, an access block's clients, the **Pass client
identity** step, the client group and scope conditions, and
`${client.…}` and `req.client` in templates and scripts. An older file
that holds none of the old names imports as before. One that holds any
of them is refused with "Proxy users and callers were renamed to
clients; this export predates that change and cannot be imported.
Export it again from an upgraded server.", since it would otherwise
import without its clients. Upgrade the server the file came from and
export again, or replace the old names in the file by hand: a file that
no longer holds one imports. The names are looked for in all of the
file's text, so an older file whose description or recorded body merely
mentions one, `proxy_user_id` say, is refused too.
