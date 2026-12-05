# Environments

Design note, 2026-11-29. Status: agreed in discussion; steps 1 and 2 built
(5e6030230), step 3a (variables per environment) built (7f195356d), 3b
(settings) built (2495b1fbd), 4a (releases per environment) built
(c202070e3), 4b (preview gives way to environments) built (e52f0cd6c),
4c (promotion, the overview, the list's columns and the header picker)
built (41d950704, d1fe42729), 4d (stores, caches and gates per
environment) built (24dafff03, 87a22ea5c), 4e (triggers per environment)
built (4fc872e30), 4f (compiled sets per environment)
built (7f3496060), 5a (the release directory) built (e3e42f906), 5b (the git settings and connection) built (81b9549d1), 5c (writing on promote) built (ad82702c2), 5d (reading and import as ready) built (0109d8442), 5e A+B (drift and writing back) built (fd612e53b), 5e C (the remote column from its branch, sending to it, importing a hotfix from it) built (f33ad2784), 6 (compiling chosen per environment; remote environments run nothing here) built. Read against `main` at 481577e2b.

## The problem

A customer runs the same pipelines in several stages: Dev, QA, Prod. Each
stage points at other upstreams, holds other secrets, and runs its own
version of the pipelines. Prod usually sits on a machine of its own, often
with no network path to the test machine; the test machine may host several
stages side by side.

The product cannot express that today. Three things are asked for:

- set an environment on a reverse site;
- set an environment per proxy user;
- promote a pipeline to an environment.

Environments are a licensed feature.

## What exists today

- **`Testing.Environment`** is a named set of variables: `name`,
  `description`, `color`. A variable is global or belongs to one environment,
  and an environment's value overrides a global one of the same key
  (`Testing.VariableSubstitutor`, cached per `{tenant, environment}`).
- **Who uses it:** a mock or spy (`Test.environment_id`), a scenario (one run
  per `environment_ids`), and the auth-profile token cache.
- **Who does not:** pipelines resolve global variables only.
  `Pipelines.TenantVars.environment/1` always answers `nil`, and its
  moduledoc names it the one place that will decide otherwise.
  `VariableManifest` asks it with `nil` too. Reverse sites, proxy users,
  replay and a pipeline's Request/Authorize steps have no environment.
- **`is_active` and `set_active`** have no effect (the user guide says so).
- **Licensing:** there is no `:environments` feature. Create and update of an
  environment sit under `:variables`; destroy is ungated on purpose, so a
  lapsed licence can always remove one.
- **Releases** (`Pipelines.Releases`) are the nearest thing to promotion.
  With release control on, a save is the *candidate* and traffic gets
  `pipelines.released_revision`. Preview traffic gets the candidate: the
  preview token, proxy users in `release_preview_proxy_user_ids`, a replay
  pass. That is a fixed two-stage model.
- **Per-proxy-user pins:** `compiled_pipelines_version`, `mock_version`,
  `spy_version` ride from `Proxy.Authenticator` (and
  `ProxyClientCertStore`) through `auth_info` onto the exchange and into
  `Pipelines.Engine`. On the reverse door the proxy user comes from
  `Proxy.ReverseSignIn`, per request; the pins do not appear to apply there.
- **Release files** already carry pipelines, frozen tests, triggers and a
  `requires` manifest of variables (secrets by name and kind only), and
  import matches records by name, not id.

## Decisions

1. **An environment is a sub-part of a tenant**, with a name, a colour and a
   place in an **order** (Dev → QA → Prod).
2. **Different environments run different pipeline revisions**, also on one
   machine.
3. **Not strict.** The order guides promotion, it does not block. Activating
   any release anywhere, or editing directly on Prod, is allowed; the
   product shows it.
4. **Each environment has its own settings.**
5. **Environments may live on separate machines with no connection between
   them.** Prod most likely has its own machine; a test machine may host
   several environments.
6. **Git carries releases between machines (option a).** The installation is
   the master copy of what is edited; git is the transport and the history.
   Git as the source of truth (option b, GitOps) can come later on the same
   file format.
7. **Per user means the proxy user.** Console users get no environment.
8. **Developers promote.** No new role; the gate in front of Prod is the
   git review on Prod's branch or activation on the Prod machine.

## The model

### An environment

| Field | Meaning |
|---|---|
| `name` | Unique per tenant, the same name on every machine |
| `color` | Shown in the header picker and the list columns |
| `position` | Its place in the order |
| `source` | `:saves` (follows saves, like Dev) or `:releases` (takes releases only) |
| `git_branch` | The branch its releases are written to and read from, optional |
| `location` | `:local` (runs on this machine) or `:remote` (another machine, reached through git) |

Every tenant always has one environment, the default. It holds the global
variables; its requests are the ones in no environment, Live.

Every tenant also has one built-in environment, **Saved** (`builtin`): made
with the tenant, first in the order, following saves, on this installation,
never deleted. With the licence it is an ordinary first environment that can
be renamed and given variables and settings of its own. Without it, Saved
and the default are all the free tier gets: a proxy user, a reverse site, a
replay or Try it out can run requests on the saved pipelines before a
release makes them live, which is what the release preview gave before
environments replaced it.

`is_active` and the `set_active` route are removed.

### What belongs to an environment

On the machine that runs it:

- the release it serves (or the saves, for `source: :saves`);
- its variables, over the tenant's global ones;
- its settings, overriding the tenant's (recording, redaction, timeouts,
  retries, error detail), the Configuration step's keys; retention stays
  the tenant's (see step 3b);
- its reverse sites;
- its stores and response cache;
- its traffic, recordings, executions and trigger runs.

Tenant-wide, shared by all its environments: pipelines and their
revisions, tests, API definitions, plugin settings, proxy users, members,
certificates, usage plans, trusted issuers.

### Which environment a request runs in

1. The signed-in proxy user's `environment_id`, if set (both doors).
2. Else the reverse site's `environment_id`.
3. Else the default environment.

A proxy user wins over a site, so a tester account can reach QA through any
hostname. The environment is stamped on the exchange.

### What the environment decides

- **Variables:** `TenantVars.environment/1` takes the request, not the
  pipeline. `VariableManifest` checks against the target environment.
- **Pipelines:** the revision each pipeline runs. `released_revision` (one per
  pipeline) becomes one row per `(environment, pipeline)`. Call steps resolve
  their callee in the same environment.
- **Settings:** the environment's overrides over the tenant's.
- **Stores and cache:** keyed by environment, so QA's counters never touch
  Prod's.
- **Triggers:** a schedule or consumer lists the environments it runs in
  (Live, and named ones), and runs in each on its own, with the pipeline
  that environment serves. A trigger listed in two places runs twice; the
  Triggers tab says so. (The earlier idea, a trigger running wherever its
  release is active, was dropped in 4e: an environment that follows saves
  has no release, and a release's frozen trigger cannot be switched off in
  one place.)

### Compiled modules

Each environment with `source: :releases` needs a compiled module set.
Environments running the same release share one, so environments that have
not diverged cost nothing extra. An environment that follows saves runs
interpreted, as preview traffic does today, at one database read per
request; that is acceptable for Dev, and its traffic is low.

### What it replaces

- **Release control and the candidate** become two environments: one that
  follows saves and one that takes releases.
- **`release_preview_proxy_user_ids`** becomes a proxy user's environment.
- **`compiled_pipelines_version` pins** are covered by an environment and can
  go once promotion is per environment.

The product is unreleased, so these are replaced outright and every caller is
updated.

## Promotion

### On one machine

**Promote** on a release activates it in the next environment in the order.
Before it runs it shows what changes and which variables the target lacks;
activation refuses while one is missing or of the wrong kind, as it does
today. A single-pipeline Promote is a shortcut that makes a one-pipeline
release. Pipelines call each other, so the release, not the pipeline, is the
unit.

### Between machines, through git

- An environment with a `git_branch` gets every release activated in the
  environment before it written to that branch: one file per pipeline,
  stable order, no database ids or timestamps, so a diff reads cleanly.
- The release file records where it came from: installation, environment,
  release version, who promoted it.
- The machine that runs the environment polls the branch and imports a new
  commit as a *ready* release. Activation happens there, unless that
  environment is set to activate on arrival.
- Secrets never go into git, only their names and kinds. Frozen tests hold
  recorded traffic and are masked, or left out by a setting.
- A machine needs only to reach git, never the other machine. The CLI can
  carry the same file in CI for a customer without git.

### Drift

Prod shows a pipeline edited since the release it imported ("edited on
Prod"). The edit can be released from Prod and written back to git the same
way, and merged into Dev's branch: the hotfix path. A machine reports only
on itself; the Prod column on the test machine shows what was last written
to Prod's branch, not what Prod runs live.

## UI

- **Environment picker** next to the tenant picker, with the colour. It
  lists this machine's environments (one marked "follows saves") and the
  remote ones. Monitor, Executions, Variables, Sites and Schedules follow it.
- **Pipelines list:** one column per environment with the version it runs
  (`draft`, `1.4`, "not released", a warning for "edited on Prod"), and a
  **Promote** button per row and per environment.
- **Variables:** one table, a row per key, a column per environment, so a
  missing value shows. It replaces the global list plus the environment
  select.
- **Reverse site and proxy user** forms get an **Environment** select.
- **Settings → Environments:** name, colour, order (drag), source, git
  branch, local or remote.

## Licensing

A new feature, `environments`: named environments, the order, promotion and
git transport. Without it a tenant has the default environment and Saved,
with the global variables and the tenant's settings.
Deleting an environment stays ungated, as today. `variables` keeps
environment-free variables.

## Steps

Each step is usable on its own.

1. **The model.** The `environments` feature (environment writes, an
   environment's variables, and their reading at run time); `position`
   and `reorder`; drop `is_active`; an Environments page in the tenant
   admin. `source`, `git_branch` and `location` arrive with the steps that
   use them (4 and 5), so no field exists before it does something.
2. **Requests run in an environment.** `environment_id` on proxy users and
   reverse sites; `Proxy.RequestEnvironment` resolves it from the
   exchange's `proxy_user_id` and `reverse_site_id` when the recorder
   routes the row, so both doors are covered without touching `auth_info`;
   stamped on the exchange and its executions; an Environment filter in
   Monitor and Executions. The header picker comes with step 4, and the
   pipeline engine reads the environment from the request in step 3.
3. **Variables and settings per environment.**
   - **3a, variables.** The doors put the environment on the request's
     `auth_info` after sign-in (`RequestEnvironment.put/2`), so it is
     known before the pipeline runs; `TenantVars.environment/1` reads it
     there, which reaches step settings, conditions, the response cache
     key's references, plugin secret reveals and auth-profile tokens.
     Secrets written upstream resolve in it (`PipelineHook.secret_owner/2`).
     A Request step's call keeps its caller's environment. Runs with no
     request (schedules, consumers) and plugin hosts read the global
     variables. The save check runs against every environment's kinds.
     The Variables tab is one table, a column per environment. The
     release variables check still asks for the global value; the
     warning per environment was dropped (an environment without its own
     value falls back to the global one, so nothing is missing).
   - **3b, settings.** An environment's `settings` are the Configuration
     step's fifteen keys, read by the same parser (moved to
     `Pipelines.SettingOverrides` so the environment can use it), and
     applied as the lowest layer of the request's directives
     (`Pipelines.EnvironmentSettings`): beneath every Configuration step,
     also when no pipeline matched. The Environments dialog draws the
     step editor's fields (`Components.SettingOverridesFields`); exports
     and the CLI's `apply` carry them. Retention is left out: old data
     goes by dropping a tenant's weekly partitions whole, and a shorter
     retention for one environment would mean deleting rows inside them.
     Other tenant settings (recording mode and hosts, plugin settings)
     stay tenant-wide; `record_exchange: false` covers "don't record
     Prod".
   - A Request step's URL takes a plain variable in its scheme, host and
     port (`https://{{API_HOST}}/v2`), never a `${…}` or a secret, so an
     environment names its own upstream (decided with step 4a); a value
     that is not a host and port fails the step. A reverse site's
     upstream is fixed per site.
4. **Revisions per environment**, in five parts:
   - **4a, releases per environment.** An environment's `source`
     (`releases`, the default, or `saves`). A release goes live in one
     environment (`PipelineReleaseActivation`, `EnvironmentReleases`):
     its selection over what the environment serves, under the release
     lock; going back is one more activation. Until it has one, an
     environment that takes releases serves the default environment's
     set, so existing environments did not change. The engine serves a
     named environment's set interpreted, cached per environment, its
     Call steps finding callees in the same set, its contracts read
     from the release's pins (`{:release, release}` source). The
     default environment (a request in none) is no row: release control
     is its `source`. Reached through the API's activate with
     `environment_id`; UI in 4c.
   - **4b.** The preview token, preview proxy users, preview release,
     replay pass and `compiled_pipelines_version` pins give way to
     environments. Built: the engine reads nothing of the request to
     choose what runs; a replay through the forward door picks its
     environment (None, or one of the tenant's) on a single-use
     internal token; the Releases tab's "Make live in…" puts a ready release
     live in a named environment that serves
     releases; the mock and spy pins stay. Anonymous preview on the
     live hostname is gone: a tester reaches an environment through
     their proxy user or a reverse site.
   - **4c.** Header environment picker, a column per environment in the
     pipelines list, Promote, the Releases tab, API, MCP and CLI.
   - **4d.** Stores, the response cache, Throttle and the circuit
     breaker per environment; the persistent store keyed by it. Built as
     a store key per environment, `"<tenant_id>@env-<environment_id>"`
     (`Store.Scope.environment/2`), with the tenant's store settings and
     limits counted per environment; persistent rows carry
     `environment_id` in their primary key, the nil UUID for the default
     environment (an Ash key column cannot be null, so no foreign key:
     the environment's destroy deletes them). Gates are keyed
     `{tenant_id, environment_id, name}`. The Stores tab follows the
     header picker; the MCP store tools take `environment_id`. Left for
     4e: schedules and consumers run in the default environment, and the
     sweeper drops old cache-container versions only for the tenant's own
     key, since the engine's lists are per tenant.
   - **4e.** Triggers per environment. A trigger lists where it runs:
     `runs_in_live` (default true) and `environment_ids`; each place is a
     unit `{trigger_id, environment_id}` (`Triggers.Unit`) with a runner,
     lease and state row of its own (`pipeline_trigger_states` keyed by
     `(trigger_id, environment_id)`, the nil UUID for Live). A run in an
     environment calls the pipeline that environment serves
     (`Engine.served_set/2`), resolves variables there and records its
     exchange there; `max_trigger_runs` counts `max_parallel` once per
     place. Deleting an environment takes it off every trigger and deletes
     its state rows. Exports name environments; an import matches names
     and drops the unknown ones. The Triggers tab follows the header
     picker; the trigger tools take `environment_id`. The sweeper drops
     old cache-container versions in environment stores too, against the
     set that environment serves.
   - **4f.** Compiled module sets per environment that runs releases.
     Built: every activation (and rollback) starts a background compile
     of the environment's set (`Pipelines.EnvironmentCompiles`) while the
     tenant holds the environments and compiled-pipelines licences; no
     setting. The result is recorded on the activation row
     (`compile_state`, `compiled_version`, `compile_error`), written only
     while it is still the environment's newest. The compiler takes the
     release's view (`{:release, release}` schemas, the activation's API
     versions). Sets that compile the same share a version through a
     share key in the version's metadata, so QA and Prod running one
     release, and a rollback, cost no second compile. The engine runs the
     version, with callees from the environment's set, and falls back to
     interpreted until then or when the module cannot be used. The pruner
     keeps the versions environments run, gives environment builds a
     keep count of their own, and leaves them out of Live's version
     list. A compile left undone (a stop during it, a licence added
     later, a failure, a version pruned or made stale by an upgrade) is
     tried again at boot and on each tenant's cleanup
     (`EnvironmentCompiles.recover/1`). The Releases tab's environment strip says "Compiled
     vN, shared with …", "Compiling…" or "Not compiled". Trigger runs and
     environments that follow saves stay interpreted.
5. **Git transport**, in five parts:
   - **5a, the file format.** A release as a directory
     (`ExportImport.ReleaseDirectory`): `release.yaml`, a file per
     pipeline, schemas, API definitions and step files apart, sorted
     keys, no `exported_at`, `number` or database ids (a pipeline and a
     proxy user go by name; `read/1` gives each name a UUID no record
     has, so the importer matches by name), so the same release always
     gives the same bytes. `source` records the installation
     (`INSTALLATION_NAME`, else the host name), the release and, from
     5c, the environment and who promoted it; the import keeps it in
     `imported_from`. A ZIP holding `release.yaml` imports as a ready
     release; the API and MCP export take `layout: directory`, the
     Releases tab exports a ZIP, the CLI `releases export --dir` and
     `import DIR`. No git yet.
   - **5b.** Each environment's `git_branch`, `location` and
     `activate_on_arrival`; a git connection per tenant (repository, a
     Vault-encrypted credential, poll interval, 60 s by default);
     `git` and `openssh-client` in the runtime image. Built: the fields
     on the Environments dialog, `Pipelines.GitConnection` in a section
     below the list, and `Pipelines.Git`, which runs git with the
     credential in a directory of its own and a deadline; **Test
     connection** lists the branches and stores the ssh host key the
     first run took.
   - **5c.** Writing on promote: an activation writes the release to
     the next environment's branch (an Oban job), recorded on the
     activation as the compile is.
   - **5d.** Polling and import as ready on the machine that runs the
     environment, activation on arrival when set; a commit the machine
     wrote itself is skipped. An import refuses only for the default
     environment without release control.
   - **5e.** Drift ("edited on Prod"), writing back from Prod, and the
     remote environment's column from its branch. Built in two parts.
     A+B: a pipeline saved past what the environment's branch last held
     shows "edited here"; an import that saves over such edits names
     them; a release made live in Prod that did not come from its branch
     is written back to it, never over a commit Prod has not read. C:
     the test machine reads remote environments' branches without
     importing, their column shows what is on the branch, Promote and
     Make live in… into a remote environment write to its branch (the
     activation stays as the record), and an Import action takes a
     hotfix from the branch in as ready; no write lands over a hotfix
     not taken in, and taking it in sends the refused writes again.
   Decided: shell out to `git`; one connection per tenant; push to the
   branch, the gate being Prod's activation by hand; recorded values
   masked by default, frozen tests optionally left out; `promoted_by`
   a display name, never an email address; an import over Prod's edits
   lands as ready and names them.

6. **Remote environments run nothing here; compiling is chosen.** An
   environment's `compile_releases` (off by default, not for a remote
   one) decides whether a release made live in it is compiled; turning
   it off runs it interpreted at once. A remote environment cannot be a
   proxy user's or reverse site's, a place a trigger runs in or a
   replay's environment; an environment cannot turn remote while one of
   them names it, and the migration cleared the references there were.
   A remote environment is made live in without a variable check here.

The internals guide and the user guide (`variables-and-auth-profiles.md`,
`pipelines.md`, `reverse-proxy.md`) change with each step.

## Open questions

- **Mocks and spies.** Should a mock or spy say which environments it applies
  in ("mock the payment provider in Dev and QA, never in Prod"), with
  variables taken from the request? That changes what `Test.environment_id`
  means today.
- **A webhook for git.** Polling every interval (5b) may be slow for some;
  whether a push hook from the git host speeds it up.
- **Per-environment promote rights.** Developers promote everywhere for now;
  a "may promote here" setting on the membership waits for a customer to ask.
- **Option b later.** What has to hold for git to become the source of
  truth: every authored thing in a file form that round-trips, and checks on
  every synced commit.
