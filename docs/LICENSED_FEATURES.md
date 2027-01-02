# Licensed Features

> **Note.** There is no licensed tier on offer yet, and the features in this
> file may move to the free tier later, as many already have. Until a feature
> has moved, it is not free to use: it needs a license key, and enabling it
> without one is a breach of the license. The license gate
> also serves as an incubator: a new feature can sit behind it until it is
> ready to be released, so some entries below are features that have not been
> released yet rather than features held back for a paid tier.

This document catalogs every feature gated behind the license/"PRO" system, what
each gate actually blocks, and how the installation behaves on the free tier.

It was compiled by verifying each feature against the enforcement code — not the
config or the UI labels — because several "licensed" features gate only a
*control* or *config surface* while the underlying engine runs unrestricted on
free tier. Treat this file as the source of truth for what "licensed" means
per-feature; verify against code before relying on any status here.

## Relationship to the software license

The repository is licensed under the [Elastic License 2.0](../LICENSE). Its
second limitation is what backs every gate below: a user may not move, change,
disable or circumvent the license key functionality, nor remove or obscure the
functionality it protects. The gated code is in the tree deliberately, so that it
can be read, reviewed and built; what the license withholds is the right to
switch it on without a key. Every mechanism in this file is therefore "license
key functionality" in the sense of that clause, from `pro:` in `config.exs` and
`feature_enabled?/1` down to `strip_unlicensed_settings`.

## Free in every edition

These need no key and no feature flag, and work the same in both editions:
the reverse proxy (its listeners, sites and server certificates), client
sign-in at reverse sites (API keys, trusted issuers and token subjects,
groups, access blocks on pipelines, usage plans, the Pass client identity step and
the token endpoint), pipeline triggers, auth profiles, the protocol bridging
policy, variables, every setting of the Configuration
plugin, and scheduled pipeline tests, probes and scenarios. None of them is
in `@valid_features`, and no code path checks a licence for them.

## Mechanics

- **Licence key:** stored in the single-row `installation_settings` table
  (`Accounts.InstallationSettings`, read and written through
  `Licensing.Store`), entered in the UI: the first-run setup page, the tenant
  page's Configuration tab, or the admin panel's License tab; the form is
  offered to users `Licensing.manageable_by?/1` admits (the `is_super_admin`
  attribute), never on a tenant-admin membership alone. `Licensing.Loader`, a
  supervisor child started right after the repos and PubSub and ahead of Oban,
  reads the row at boot (retrying for up to 30 s while the database is not
  ready), verifies it with `Licensing.License.parse/2` against the Ed25519
  public key embedded in `licensing.ex`, stores the result in `persistent_term`,
  and then takes the boot feature snapshot; it re-reads the row every minute,
  which is how a change reaches instances that are not Erlang-clustered. Saving
  a key from the UI goes through `Licensing.install_key/1`: verify, store, apply
  locally, broadcast on PubSub so a clustered instance reloads at once. The key is `RPL1-` plus
  base64url of a JSON payload (`v`, `id`, `name`, `issued`, `expires`, optional
  `features`) followed by the 64-byte signature over that payload. A key that
  fails verification is never stored; one that stops verifying later (or
  expires) is reported by `Workers.LicenseExpiryChecker` as a notification and
  leaves the installation in Free mode. `pro?/0` is `true` when the compile-time
  `:pro` flag is set (dev/test only; no environment variable sets it) or when a
  full key (no `features` list) is within its expiry plus a 14-day grace period
  — and only in the licensable edition: `config :alternera, :pro_edition`
  (`ALTERNERA_PRO=true` in a release) says whether the installation may
  hold a licence at all. Without it `pro?/0` is `false`, a stored key is ignored
  (one warning at boot), `install_key/1` is refused, and the key form, the admin
  panel's License tab and the gated sections of the user guide are hidden.
  A key with a `features` list enables only those, through `feature_enabled?/1`,
  without making the installation PRO. Features read at boot (metrics
  collection, the resource packages, the secure relay's ALPN offer) read the
  boot snapshot and take effect on the next restart after a key is saved.
- **Central check:** `Alternera.Licensing.feature_enabled?/1`
  (`lib/alternera/licensing.ex`). Each feature reads
  `config :alternera, :features` per-feature and falls back to a default. On
  the free tier every feature returns `false` unless individually overridden —
  **except** `@free_features`, which fall back to `true` (enabled on free).
- **Free-by-default features:** `@free_features` in `lib/alternera/licensing.ex`
  (currently `test_staleness`, `secure_ingress` and `assistant`). These keep their flag — the atom, every
  `feature_enabled?/1` call site, and the config override — so they can be re-gated
  later by removing them from that list; a `%{feature => false}` override still
  forces them off.
- **Boot-safe variant:** `feature_enabled_at_boot?/1` reads a `persistent_term`
  snapshot taken at app start; used only in supervisor `init/1` (must not call
  `feature_enabled?/1` there). A feature added by hot-reloaded code after boot
  is missing from the snapshot: it is evaluated live until `Licensing.Loader`'s
  next reload tick heals the snapshot (the loader is its single writer), and is
  frozen from then on.
- **Canonical enumeration:** `@valid_features` in
  `lib/alternera/licensing.ex`. `feature_enabled?/1` raises `ArgumentError`
  on unknown atoms.
- **Ash policy wrapper:** `Alternera.Policies.FeatureEnabled` — a `SimpleCheck`
  used as `forbid_unless {Alternera.Policies.FeatureEnabled, feature: :x}`.
- **Super-admin wrapper:** `Alternera.Policies.SuperAdminCheck` — returns true
  only if `actor.is_super_admin AND feature_enabled?(:super_admin_bypass)`.

> **Not the license system.** `Alternera.Features`
> (`lib/alternera/features.ex`) is a separate, plain on/off toggle set
> (`probes_enabled`, `scenarios_enabled`, `observatory_enabled`) read from the
> same `:features` config key. These are operational toggles, **not** licensing.
> The probe and scenario schedulers check only `Features.*`.

## What "licensed" means per feature

Every feature falls into one of three categories:

- **Fully gated** — the feature genuinely does not work on free tier.
- **Control/config gate** — the runtime engine runs free on the interpreted or
  default path; only a control, config surface, or restriction knob is licensed.
- **Automation gate** — manual/on-demand use is free; only scheduled/automated
  execution is licensed.

| Feature | Category | What's gated | Free-tier reality |
|---|---|---|---|
| `super_admin_bypass` | Fully gated | Cross-tenant "god mode", denied at Ash authz + routes + JSON:API | Super-admin demoted to a normal tenant admin |
| `multi_user` | Fully gated | User-record *creation* (Ash `create` policy) | Single-user install; can't invite/create users |
| `multi_tenant` | Mostly controls | Tenant switcher, switch action, member CRUD, search-share flag; plus membership list truncated to 1 | Pinned to one org; engine runs single-tenant |
| `compiled_pipelines` | Control only | *Compiling* pipelines into versioned modules (`CompilationSupervisor.compile_tenant/2`, MCP activation, Pipelines page controls); evaluation is free | Pipelines run, always interpreted |
| `compiled_tests` | Control only | The Tests page's compile and activate controls for mocks and spies; evaluation is free | Mocks and spies run, always interpreted |
| `compiled_clients` | Control only | Per-client version-pinning dropdowns | Clients work; can't pin per-user versions |
| `rate_limiting` | Config only | The Settings rate-limit card; enforcement engine is ungated | Can't configure → stays at disabled default |
| `test_staleness` | Free detection | Kill switch for all staleness detection | Free: manual "Check Staleness" button + candidates + `update_available` |
| `advanced_staleness` | Automation + tuning | The hourly cron fan-out + tuning of the five `staleness_*` tenant settings | Manual staleness checks with the default tuning only; no background scanning |
| `metrics` | Fully gated | The collector engine (GenServer not started) + dashboard | No metrics collection, no Metrics tab |
| `environments` | Config surface + runtime | `Environment` writes and `reorder` (destroy stays free), writes of a non-global `Variable`, setting `environment_id` on a `Client` or `ReverseSite` (clearing stays free), the Environments page and the environment selects and filters, the reading of an environment's variables (`VariableSubstitutor`), the environment a request runs in (`RequestEnvironment`) and the applying of its settings (`EnvironmentSettings`), all for every environment but the tenant's built-in Saved one | The built-in Saved environment only: clients, reverse sites, replays and Try it out can run requests in it, on the saved pipelines, with the global variables and the tenant's settings; everything else resolves the global variables and runs in none; stored environments, their variables and the users' and sites' choices stay and come back with the licence |
| `secure_ingress` | Free (in `@free_features`) | TLS + client-certificate auth on the shared proxy port (`Proxy.SecureIngress`, `lib/alternera/proxy/secure_ingress.ex`); free so unlicensed installs are not pushed into sending `Proxy-Authorization` in cleartext | Free: TLS on the proxy port with password / IP / client-cert auth |
| `secure_relay` | Fully gated | The companion relay's channel auth: `Proxy.SecureIngress` withholds the `rpsr/1` ALPN token from its offer when unlicensed (`alpn_offer/0`, boot snapshot), and the handshake path refuses an `rpsr/1` channel as a second line of defence | A relay still connects over `http/1.1` (per-request auth, no channel identity or real-client attribution) |
| `version_history` | Read-gated (UI + MCP + JSON:API) | Reading paper-trail *version history* for settings, tests, and pipelines across every surface | History still recorded; UI hidden; MCP returns `feature_not_licensed`; JSON:API reads filter to empty |
| `advanced_retention` | Config surface | Per-table retention, non-week partition intervals, cleanup-cadence tuning | Free: one weekly retention value (0–12, 0 = keep forever) for **all** tables + fixed 1h cleanup; the worker drives every table from it |
| `masking_access` | Config surface + read path | The `view_unmasked` flag on a membership and on an API key, and the tenant setting `allow_filter_on_masked_data` | Masking works as before and administrators see recorded values; stored flags are kept but ignored; the search setting is ignored and every search matches stored values |
| `synchronized_store` | Config surface + runtime | A pipeline store's `kind: :synchronized` and its `on_unavailable` (`Pipelines.StoreConfig` policy, Stores tab, MCP `update_store_config`), and the routing of its keys to one owner node (`Store.Limits.mode/2`) | No store can be made synchronized; a stored one can be set back to local. A synchronized store whose licence lapses works as a local one at once: each node keeps its own entries |
| `persistent_store` | Config surface + runtime | A pipeline store's `kind: :persistent`, its `when_full`, `reads`, `during_outage` and `read_cache_ms` (`Pipelines.StoreConfig` policy, Stores tab, MCP `update_store_config`), the routing of its keys to the database (`Store.Limits.mode/2`) and the sweep of its expired rows | No store can be made persistent; a stored one can be set back to local, which deletes its rows. A persistent store whose licence lapses works as a local one at once; its rows stay unread |
| `scheduled_trust_updates` | Runtime | The scheduled download and apply of Mozilla's list of removed roots (`Workers.TrustedRootsUpdateChecker`), which flags or turns off the roots it names; the Daily/Weekly/Monthly choices on Admin → Trusted roots | The check does not run; a stored interval stays stored. Check for update, the removed-root policies, the root switches and the blocklists keep working |
| `collaborative_editing` | Runtime (per join) | More than one person editing a pipeline or a test, or reviewing a tenant's failing and stale tests, in one live session (`Editing.Session`, `Review.Session`) | One person edits or reviews at a time, with any number of agents and watchers; a second person is offered watching instead |
| `people_mail` | Runtime | Mail Alternera sends to people other than the administrator: an alert to the people told about its system who have no login (`Alerts.Mail`) | Nobody else is mailed; the alert's timeline says who was not mailed, and they see it when they sign in. Receiving mail (`POST /api/mail/inbound`) is free |
| `resources` | Fully gated (boot + live) | Resource packages' records: the resource repo, the Resources page and Workbench tabs, the JSON:API routes, the MCP tools, export and import of records, Resource lookup steps and Script's resource calls | No Resources entry, routes or tools; Resource lookup steps fail with `resource_error`; existing records stay in the database, and can still be deleted |
| `assistant` | Free (in `@free_features`) | The assistant sidebar, its Admin → Assistant page, the conversation key and the assistant MCP tools (`Assistant.Availability.licensed?/0`) | Free: a super admin chats with the assistant once a backend is set up on Admin → Assistant |

## Per-feature detail

### `super_admin_bypass` — Fully gated

Gates whether the `is_super_admin` user attribute actually grants cross-tenant
access. The attribute always exists; this flag decides whether it does anything.
Enforced at the data/authorization layer, so a free-tier super admin is
functionally a plain tenant admin everywhere — not merely hidden buttons.

**Free tier:** No cross-tenant access, no `/admin` panel, no tenant
create/delete/disable (deletion rules: [TENANT_DELETION.md](TENANT_DELETION.md)), no super-admin API keys. Acts only within tenants they are
an explicit member of.

**Enforcement:**
- `lib/alternera/policies/super_admin_check.ex` — core Ash check
  (`bypass` in resource policies, e.g. `accounts/user.ex`)
- `lib/alternera_web/plugs/require_super_admin.ex` — `/admin` route plug
- `lib/alternera_web/live/admin_live.ex` — Admin LiveView mount
- `lib/alternera_web/ash_json_api_router.ex` — JSON:API cross-tenant access
- `lib/alternera_web/live_user_auth.ex` — LiveView tenant resolution
- `lib/alternera_web/components/layouts.ex` — top-nav Admin link
- `lib/alternera_web/live/tenant_show_live.ex` — tenant mgmt actions
- `lib/alternera_web/live/tenant_show/api_tab.ex` — super-admin API keys
- `lib/alternera_web/live/tenant_show/user_api_tab.ex` — Super Admin key role
- `lib/alternera_web/components/replay_modal.ex` — auth-profile mgmt path

### `multi_user` — Fully gated

Gates creation of additional `User` records. Enforced at exactly one site — the
Ash `create` policy on the User resource — as a hard functional gate, not a hidden
button.

**Free tier:** Single-user installation. Only the seeded default admin exists;
cannot create/invite new users. Existing users can still self-update.

**Interaction note:** the create policy sits after three `bypass` policies
(AshAuthentication interaction, `SuperAdminCheck`, system actor). The invite flow
passes `actor: current_user` via a plain `Ash.create`, so the AshAuthentication
bypass does not apply; `SuperAdminCheck` is itself PRO-gated, so on free tier even
a super admin cannot create users.

**UI (single-user redundancy):** the tenant-admin **API & Integration** tab
(org-level API-key administration across users) is hidden on free tier via
`:if feature_enabled?(:multi_user)` in `tenant_show_live.html.heex` — on a
single-user install it is redundant with the personal **Settings → API** page
(`UserApiTab`), which handles the full key lifecycle (create/edit/regenerate/
revoke/delete) for the user's own keys. Hiding it removes no free capability.

**Enforcement:**
- `lib/alternera/accounts/user.ex` —
  `policy action_type(:create)` with `forbid_unless {FeatureEnabled, feature: :multi_user}`
  (the data-layer gate)
- `lib/alternera_web/live/tenant_show_live.html.heex` — API & Integration
  tab slot + content branch (UI redundancy gate, per above)

### `multi_tenant` — Mostly controls

Gates the ability to belong to, switch between, and manage membership of more than
one tenant, plus cross-tenant search sharing. The multi-tenancy engine itself
always runs (every install has ≥1 tenant, `tenant_id` scoping is everywhere);
what's gated is the multi-org controls layered on top. One functional exception:
`licensed_tenants/1` truncates the switcher's membership list to the first
tenant on free tier. It caps the *list only* — never an access check and never
the re-homing choice, both of which read the uncapped
`load_enabled_memberships/1`. Capping those refuses a free-tier user every
membership but the first, and a licence lapse leaves extra membership rows
behind for exactly that to bite.

**Free tier:** Single-organization experience. Tenant switcher hidden; switching
rejected; member add/role/disable return "requires a PRO license" (member
*removal* stays allowed — it moves back toward the single-user shape); saved
searches can only be private.

What "switching rejected" gates is the *write*. A free-tier user who still holds
a second membership — the create action is gated, so these come from a licence
lapse — can open it as a `?tenant_id=` tab context, but cannot make it their
stored default: `TenantSwitchController` and the MCP `switch_tenant` tool both
refuse. Reading a tenant you hold a live membership in is not the licensed
thing; managing more than one of them is.

**Enforcement:**
- `lib/alternera_web/live_user_auth.ex` — `licensed_tenants/1` truncates the
  `:user_tenants` switcher list to 1 (functional, but see below: nothing renders
  it on free tier)
- `lib/alternera_web/controllers/tenant_switch_controller.ex` — switch blocked
- `lib/alternera_web/components/layouts.ex` — tenant switcher hidden (UI only)
- `lib/alternera_web/live/tenant_show/users_tab.ex` — member CRUD events
- `lib/alternera_web/live/search/advanced_search_tab.ex` — `shared` flag forced false (control only)

### `compiled_pipelines` — Control only

Gates *compiling* pipelines into persisted, versioned compiled modules
(`Alternera.CompiledPipelines.Tenant<id>_v<N>`) and activating one. Does
**not** gate evaluation: `Pipelines.Evaluator` runs in compiled or interpreted
mode with no licence check, and pipelines still match and apply on the free
tier via the interpreted path.

**Free tier:** Pipelines run, always interpreted. Cannot compile or activate a
compiled version; the compilation bar on the Pipelines page is hidden unless a
version is still active, and switching back to interpreted mode stays open.
Deleting a stored version needs the feature on both the Pipelines and the
Tests page.

**Enforcement:**
- `lib/alternera/pipelines/compilation_supervisor.ex` —
  `compile_tenant/2` returns `{:error, :feature_not_enabled}` without the
  feature; every compile path (Pipelines page, MCP `compile_pipelines`, test
  controller) goes through it
- `lib/alternera/mcp/pipelines_tools.ex` —
  `ensure_compiled_pipelines_enabled!/1` on `activate_compiled_pipelines` with
  a version (activating `null` and `deactivate_compiled_pipelines` stay open)
- `lib/alternera_web/live/pipelines_live/index.ex` —
  `has_compile_permission?/2` ANDs the feature with the role;
  `set_active_version` refuses a non-nil version and `delete_version` refuses
  outright

### `compiled_tests` — Control only

Gates *compiling* mocks and spies into versioned modules and activating one,
on the Tests page. Does **not** gate evaluation: mocks and spies match and
answer on the free tier via the interpreted path. The gate lives only in the
LiveView; `Alternera.Testing` has no licence check of its own.

**Free tier:** Mocks and spies run, always interpreted. The compile panel is
hidden unless a compiled version is still active; disabling compiled mode and
activating no version stay open.

**Enforcement:**
- `lib/alternera_web/live/tests_live.ex` — `compiled_tests_licensed?/0`
  on `submit_compile`, enabling `toggle_compiled_enabled`, a non-nil
  `set_active_version`, `delete_version`, `download_source` and the compile
  modal
- `lib/alternera_web/live/tests_live.html.heex` — Compilation Controls
  panel hidden (`show_compile_panel?/2`)

### `compiled_clients` — Control only

Gates only the per-client version-pinning selectors (assigning a specific
compiled mock or spy version to an individual client; which pipelines a
client runs follows its environment, not a pin). Client CRUD is ungated,
and the per-user version attributes (`mock_version`, `spy_version`) are honored
at runtime unconditionally.

**Redundancy note:** the dropdown only appears when compiled versions exist, and
those can only be created via `compiled_tests`. With no compiled versions there is
nothing to pin regardless, so this gate is largely secondary.

**Free tier:** Clients work normally; per-user compiled-version dropdowns
hidden.

**Enforcement:**
- `lib/alternera_web/live/tenant_show/clients_tab.ex` — `has_any_versions?/2`
- `lib/alternera_web/live/tenant_show/clients_tab.html.heex` — version dropdowns wrapped

### `rate_limiting` — Config only

Gates only the tenant Settings "Rate Limiting" configuration card (view/edit/save
of thresholds and the enabled toggle). Runtime enforcement is **not** gated:
`RateLimiting.RateLimitChecker` reads only the tenant DB flag
(`Settings.get_rate_limit_enabled/1`), with no license check anywhere in the
enforcement path.

**Free tier:** Rate limiting stays at its disabled default (DB default is `false`,
and the only way to enable it / set thresholds is the licensed Settings UI or the
MCP `update_tenant_rate_limits` tool).

> **⚠️ Sharp edge:** because the checker never consults the license, a tenant that
> already has rate limiting enabled (set while licensed, or via a super-admin /
> system actor / MCP tool) will **still be enforced on free tier**, even though
> the config card is hidden.

**Enforcement:**
- `lib/alternera_web/live/tenant_show/settings_tab.ex` — `section_feature_enabled?("rate_limits")`
- `lib/alternera_web/live/tenant_show/settings_tab.ex` — edit/save blocked
- `lib/alternera_web/live/tenant_show/settings_tab.html.heex` — settings card hidden
- Enforcement (ungated): `lib/alternera/rate_limiting/rate_limit_checker.ex`

### `test_staleness` — Free detection, PRO scheduled scan

**On-demand detection is free** — `test_staleness` is listed in `@free_features`,
so `feature_enabled?(:test_staleness)` returns `true` even without a PRO license.
The manual "Check Staleness" button, the `TestUpdateCandidate` create/read/apply/
dismiss workflow, and the `update_available` flags all work on the free tier. An
explicit `config :alternera, :features, %{test_staleness: false}` override
still forces the whole feature off (it's a kill switch, not the PRO boundary).

**The automated scan and all tuning are licensed** — the `advanced_staleness`
feature (not in `@free_features`, so it defaults to `pro?()`). It gates two
things:

1. **The scheduled scan.** The `TestStalenessChecker` cron ticks hourly
   (`0 * * * *`, overridable via `TEST_STALENESS_CRON`) and fans out
   per-tenant jobs only when `feature_enabled?(:advanced_staleness)`. When
   unlicensed, the empty-args fan-out no-ops (`{:ok, %{skipped: true, reason:
   :scheduled_scan_requires_pro}}`); a free user gets staleness whenever they
   press the button, but no background scanning. The effective per-test
   cadence on licensed installs is the tenant's
   `staleness_check_interval_hours` setting (default 4h) — recently checked
   tests are skipped each tick.
2. **Tuning.** All five `staleness_*` tenant settings
   (`staleness_sample_size`, `staleness_similarity_threshold`,
   `staleness_window_hours`, `staleness_check_interval_hours`,
   `staleness_max_pending_candidates`, riding `update_testing`) are gated:
   free installs run detection with the attribute defaults (10 / 0.7 / 24h /
   4h / 10) and the tuning UI is hidden. Reverting a field to its default
   stays allowed after a license lapse (`ChangingAnyAttribute` semantics).

The manual button and the cron share `TestStalenessChecker.perform/1`: the
manual path enqueues a **per-test** job (runs on every tier), while the cron
enqueues the **empty-args** fan-out (gated). See the worker moduledoc.

**Gates:**
- `lib/alternera/workers/test_staleness_checker.ex` — `perform/1` top gate
  (`:test_staleness` kill switch) + the fan-out clause's
  `feature_enabled?(:advanced_staleness)` check (scheduled scan)
- `Accounts.Tenant` policy — `ChangingAnyAttribute` over all five
  `staleness_*` fields + `forbid_unless :advanced_staleness`
- `Mcp.SettingsTools.update_tenant_testing` — runs with `authorize?: false`,
  so it strips the five `staleness_*` fields itself when they are set to a
  non-default value and the feature is off (same pattern as
  `update_tenant_retention`); the free-tier testing fields in the same call
  still apply
- `TestUpdateCandidate` policy — data-layer `forbid_unless :test_staleness`
  (defense in depth for MCP/JSON:API/controller paths)

### `metrics` — Fully gated

Gates the performance-metrics collection engine itself, not just the dashboard.
The `Telemetry.PerformanceMetrics` GenServer is left out of the supervision tree
when disabled, and every public API goes through `ensure_started/0` which returns
`:disabled`. The Metrics tab is also hidden.

**Free tier:** No metrics collection, no snapshots, no Metrics tab. (Underlying
`:telemetry` events still fire system-wide, but nothing collects/aggregates them.)

**Enforcement:**
- `lib/alternera/proxy/recording_and_cleanup_supervisor.ex` —
  `feature_enabled_at_boot?(:metrics)`; collector not started when false
- `lib/alternera/telemetry/performance_metrics.ex` — `enabled?/0` +
  `ensure_started/0` short-circuit all APIs
- `lib/alternera_web/live/proxy_monitor_live.ex` —
  `:performance_metrics_enabled` assign; Metrics tab hidden when false

**Modules behind the gate** (feature 033 reworked all of them — see
the Metrics section of [the internals guide's Observability chapter](internals/chapters/observability.adoc)):
- `Alternera.Telemetry.PerformanceMetrics` — the aggregator. Its
  `subscribed_events/0` is the exhaustive telemetry contract.
- `Alternera.Telemetry.PerformanceMetricSnapshot` — per-tenant per-minute
  rows, LIST-partitioned by tenant, subject to `performance_metrics_retention`.
- `Alternera.Telemetry.SystemMetricSnapshot` — installation-global
  per-minute rows (one per node), pruned by the installation retention default
  in `Workers.DataCleanupWorker`.
- `AlterneraWeb.Live.ProxyMonitor.MetricsTab` — the dashboard.

### `environments` — Config surface + runtime

Named environments in an order, each with variables that override the global
ones and settings (the Configuration step's keys) that override the tenant's
for the requests that run in it. `forbid_unless {FeatureEnabled, feature: :environments}` precedes the
role policies on `Testing.Environment` for create, update and the generic
`reorder`; destroy is never gated, so a lapsed installation can remove what it
holds (environments are a `TenantDeletion` blocker, Saved aside).

Every tenant has one built-in environment, Saved (`builtin`), made with the
tenant (`Environment.ensure_saved/1`): first in the order, following saves,
on this installation, never deleted. It is the free tier's one environment,
so a free tenant can send traffic to what is saved before a release makes
it live. `Testing.Variable`
refuses to create or change a non-global variable without the feature (a
validation, since the `variables` policy covers the rest of the resource).

Unlike `variables`, the run time follows the licence: without it
`VariableSubstitutor` reads no environment's variables, so a test, a scenario
run or an auth-profile token fetch that names an environment resolves the
global variables only. The environment is dropped before the cache key is
built, so a licence change never serves a stale entry. This is a deliberate
exception to the rule that a downgraded installation keeps running what it
has: the free tier is the global variables, and an environment's values would
otherwise keep resolving with no page left to see or change them.

A client and a reverse site name the environment their requests run in
(`environment_id`). Setting one goes through a `ChangingAnyAttribute` policy
with `forbid_unless Alternera.Policies.EnvironmentAllowed`: the licence, or
the built-in Saved environment; clearing it back to none stays free.
`Proxy.RequestEnvironment` answers Saved or none without the licence,
whatever else is stored, so a lapsed installation records the rest of its
traffic under no environment. `Pipelines.EnvironmentSettings` applies an
environment's settings only with the licence too, and reads Saved as
following saves without it; they do not need `configuration_plugin`, which
gates the same keys on a Configuration step.

**Free tier:** Saved beside Live: the client and reverse site forms, the
Workbench's client and site tabs, Replay, Try it out, the header picker
and the Environment filter of the monitor and the executions offer Saved
alone (`AlterneraWeb.Components.EnvironmentTag.stages/2`). No Environments
page, no other environment, no environment variables or settings, no
environment selects in the test editor, scenarios or triggers.

**Enforcement:**
- `lib/alternera/testing/environment.ex` — `forbid_unless` policy
- `lib/alternera/testing/variable.ex` — validation on non-global writes
- `lib/alternera/testing/variable_substitutor.ex` — `licensed_environment/1`
- `lib/alternera/accounts/client.ex`, `lib/alternera/proxy/reverse_site.ex`
  (`lib/alternera/policies/environment_allowed.ex`)
  — `ChangingAnyAttribute` policy on `environment_id`
- `lib/alternera/proxy/request_environment.ex` — `resolve/2`
- UI: `lib/alternera_web/live/tenant_show_live.ex` (`tab_modes/1`),
  `lib/alternera_web/live/tests_live/editor.ex`,
  `lib/alternera_web/live/tests/scenarios_tab.ex`

### `version_history` — Read-gated (UI + MCP + JSON:API)

Gates **reading** the paper-trail version history for tenant settings, tests, and
pipelines (all three are AshPaperTrail `*.Version` resources). Recording is
never gated — the paper trail keeps writing on free tier, and moving to free
never destroys history — but *viewing* it is licensed across every read surface:
the UI viewers, the MCP version tools, and the JSON:API version endpoints.

Only **reads** are gated. The version *writes* AshPaperTrail performs on every
parent change are explicitly bypassed in the resource policy — otherwise gating
would make every Test/Pipeline/Tenant create/update fail on the free tier (the parent
change can't persist its version row). See
`Alternera.PaperTrail.VersionJsonApi` (the `bypass action_type([:create,
:update, :destroy])` before the read policy).

**Free tier:**
- **UI:** the Tenant admin **History** tab is hidden; the "Version history"
  buttons/panels in the test editor, the tests list (tree + table + row menu), and
  the pipeline editor are hidden; the standalone `/tests/:id/history` route
  redirects to `/tests`. Config **Export/Import** stays free — it lives on the
  Configuration tab, not behind this gate.
- **MCP:** `list_test_versions`, `list_pipeline_versions`, `list_settings_versions`,
  and `compare_versions` return `feature_not_licensed`. The export/import MCP tools
  stay free.
- **JSON:API:** the version endpoints filter to an empty result set (Ash filters
  unauthorized reads — the same "blocked" shape as the `TestUpdateCandidate`
  read gate); a get-by-id 404s.

**JSON:API surface (pro only, added with this gate):**
`Test.Version` and `Pipeline.Version` are exposed as
`GET /api/tenants/:tenant_id/test-versions[/:id]` and `…/pipeline-versions[/:id]`.
These are **multitenant** version resources, so tenancy scopes reads to the
request tenant automatically. `Tenant.Version` (settings history) is deliberately
**not** exposed over JSON:API — it is a global resource and would need an explicit
per-tenant filter to avoid cross-tenant reads; settings history remains available
via the UI and the (gated) MCP tool only.

**Enforcement:**
- Data/tool layer (covers MCP + JSON:API):
  - `lib/alternera/paper_trail/version_json_api.ex` — mixin injecting the
    `json_api` routes + the `version_history` read policy (`authorize_if
    {FeatureEnabled, feature: :version_history}`) and the write bypass; wired via
    `version_extensions`/`mixin` in the `paper_trail` blocks of
    `lib/alternera/testing/test.ex` and
    `lib/alternera/pipelines/pipeline.ex`
  - `lib/alternera/mcp/version_tools.ex` — the four version-read tools gate on
    `version_history_licensed?/0`
- UI (defense in depth):
  - `lib/alternera_web/live/tenant_show_live.html.heex` — History `<:tab>` slot
    + content branch
  - `lib/alternera_web/live/tests/tests_list_tab.{html.heex,ex}` — all three
    per-test history buttons
  - `lib/alternera_web/live/tests_live.{ex,html.heex}` — the `:history` route
    handler (redirects) + the history modal render
  - `lib/alternera_web/live/tests_live/editor.html.heex` and
    `lib/alternera_web/live/pipelines_live/editor.ex` — editor toggles +
    panels
- Regression tests: `test/alternera/licensing_enforcement_test.exs`
  (`describe "version_history"`) — read blocked when off, readable when on, and
  paper-trail writes still succeed when off

### `advanced_retention` — Config surface

Gates the *advanced* retention configuration; basic retention stays free. A
config-surface gate like `rate_limiting` — the cleanup engine is never gated,
only which knobs a tenant may turn.

**Free tier:** one retention value — `http_exchanges_retention`, in **weeks**,
**0–12** (0 = keep forever) — applied to **every** table. The partition interval
is fixed at weekly and the cleanup cadence at 1h. The Storage tab shows a single
"Retention (weeks, 0 = keep forever)" input.

**Pro:** per-table retention overrides, non-week partition intervals
(hour/day/month), and a tunable `cleanup_interval_hours`.

`compiled_versions_to_keep` (compiled pipeline/mock/spy versions kept per kind by
`DataCleanupWorker` → `CompiledVersionPruner`; the active and any
client-pinned versions are always kept; 0 = keep all) is a storage cap and
is **not** gated.

Uniformity is enforced by the **worker**, not by forcing all columns equal: when
`:advanced_retention` is off, `Tenant.effective_retention/2`, which every
cleanup reads, gives `http_exchanges_retention` for every table and ignores the
per-table columns — so a downgraded pro tenant's leftover per-table values simply
never take effect (nothing is clamped or dropped; non-destructive). The stored
number is counted in the stored interval, so it is converted to weeks, rounded
up: 168 hours apply as 1 week. `0` short-circuits cleanup for that table (keep
forever), and nothing else removes its rows.

A number of weeks saved meanwhile makes the stored interval `:week` as well, and
converts the other retentions with it (`Accounts.Changes.ConvertRetention`), so
it is not read as hours when the licence is back.

**Enforcement:**
- Data layer: `lib/alternera/accounts/tenant.ex` — `ChangingAnyAttribute +
  FeatureEnabled(:advanced_retention)` policy over `@advanced_retention_fields`
  (the 8 non-`http_exchanges` per-table fields + `partition_interval` +
  `cleanup_interval_hours`); reverting a field to default stays allowed. The
  `min: 1 → 0` change lives on the 9 retention attributes + `Defaults`/runtime
  config (0 = keep forever; negatives still rejected).
- MCP: `lib/alternera/mcp/settings_tools.ex` — `gate_licensed_fields(attrs,
  :update_retention)` strips the gated per-table + cleanup fields (keeps
  `http_exchanges_retention` + `compiled_versions_to_keep`).
- Runtime: `lib/alternera/workers/partition_cleanup_worker.ex` —
  `get_retention/3` (`Tenant.effective_retention/2`), the `retention_value <= 0`
  skip, and `check_cleanup_interval/2` (fixed 1h cadence when unlicensed).
- UI: `lib/alternera_web/live/tenant_show/storage_tab.{ex,html.heex}` —
  free single-input mode + read-only single value; the save handler writes only
  `http_exchanges_retention` on free.
- Regression tests: `test/alternera/licensing_enforcement_test.exs`
  (`describe "advanced_retention"`).

### `masking_access` — Config surface + read path

Masking itself is free: the mask lists, masking on every surface and the
administrator's view of recorded values (`Alternera.MaskingAccess`).
The feature adds the two things that only matter once an installation has
more than its one administrator.

- **`view_unmasked`** on `UserTenantMembership` and `ApiKey`. A validation
  on `:create` and `:update` of both refuses setting it to `true` unless
  the feature is on and the writer may see unmasked data in that tenant
  (`MaskingAccess.user_permits_unmasked?/2`); it runs under
  `authorize?: false` too, so the MCP member tools are covered, and they
  check the feature first for a plain error message. Clearing the flag is
  never gated.
- **Read path.** `MaskingAccess.unmasked?/2` counts a flag only while the
  feature is on. A stored `true` from a licensed period is kept and
  ignored.
- **`allow_filter_on_masked_data`.** Gated like the other settings fields
  (`Tenant.licensed_settings_gates/0`, so the policy, the MCP settings tool
  and the importer agree): changing it to a non-default value needs the
  feature, reverting does not. Every reader goes through
  `Settings.get_effective_allow_filter_on_masked_data/1`, which answers
  `true` while the feature is off. An unlicensed installation therefore
  searches stored values whatever it has stored; its one user is an
  administrator, who searches stored values in any case, and its API keys
  below that role read masked but search unrestricted.

### `synchronized_store` — Config surface + runtime

A synchronized pipeline store (`docs/design/SYNCHRONIZED_STORE_DESIGN.md`): one
owner node per key across the cluster, so a counter or a seen-list holds for
every node.

**Free tier:** stores are local. A store set to synchronized before a lapse
is routed as local from the next call (`Store.Limits.mode/2` reads the
feature), and can be set back to local; its `on_unavailable` is ignored.

**Enforcement:**
- `lib/alternera/pipelines/store_config.ex` — policy
  `forbid_unless :synchronized_store` on a create or update that sets `kind`
  to `:synchronized` (`Policies.ChangingAttributeTo`) or `on_unavailable`
  away from its default
- `lib/alternera/pipelines/store/limits.ex` — `mode/2` answers `:local`
  without the feature
- `lib/alternera/mcp/store_tools.ex` — `kind_licensed/1`, since
  the tools may run as the system actor
- `lib/alternera_web/live/pipelines_live/stores_tab.ex` — the
  non-default choices are disabled, with a notice, and refused on submit

### `persistent_store` — Config surface + runtime

A persistent pipeline store (`docs/design/PERSISTENT_STORE_DESIGN.md`): its entries
are rows of `pipeline_store_entries`, shared by every node and kept through
restarts.

**Free tier:** stores are local. A store set to persistent before a lapse is
routed as local from the next call (`Store.Limits.mode/2` reads the
feature); its rows stay in the database, unread, until it is persistent
again, and setting it back to local deletes them. The sweeper stops
deleting expired rows while the feature is off.

**Enforcement:**
- `lib/alternera/pipelines/store_config.ex` — policy
  `forbid_unless :persistent_store` on a create or update that sets `kind`
  to `:persistent` (`Policies.ChangingAttributeTo`) or `when_full`, `reads`,
  `during_outage` or `read_cache_ms` away from its default
- `lib/alternera/pipelines/store/limits.ex` — `mode/2` answers `:local`
  without the feature
- `lib/alternera/pipelines/store/sweeper.ex` — expired rows are
  deleted only with the feature
- `lib/alternera/mcp/store_tools.ex` — `kind_licensed/1`, since the
  tools may run as the system actor
- `lib/alternera_web/live/pipelines_live/stores_tab.ex` — the
  persistent choices are disabled, with a notice, and refused on submit


### `scheduled_trust_updates` — Runtime

The scheduled check of Mozilla's list of removed roots against the host's
root store (`Alternera.SSL.TrustStore`): a list naming a root not
marked yet is applied, and the roots it names are flagged or turned off
as the installation's and each tenant's removed-root policy says.

**Free tier:** the roots are still managed by hand: they can be turned
off or removed, certificates blocked, the removed-root policies set, and
**Check for update** downloads and applies Mozilla's list on demand. Only
the schedule is gated.

**Enforcement:**
- `lib/alternera/workers/trusted_roots_update_checker.ex` — `run/2`
  returns `:not_licensed` without the feature
- `lib/alternera_web/live/admin/trusted_roots_tab.ex` — the
  Daily/Weekly/Monthly segments are disabled, with a note, and refused on
  submit

### `collaborative_editing` — Runtime (per join)

Live editing sessions (`Alternera.Editing.Session`) let several users and
their agents edit one pipeline or test at once, and review sessions
(`Alternera.Review.Session`) let several people work through a tenant's
failing and stale tests together (**Review N updates**, **Review N
failures**).

**Free tier:** one editing user per session. The same user may edit from a
second tab; anyone else who asks to edit is refused with
`{:editor_cap, names}` and joins as a watcher, which is not limited. Editors
on other instances count, by their `Editing.Participant` rows. Agents (a client
whose actor is an API key) neither count nor are refused, so one person and
their agents can work together. Review works the same way:
`{:review_cap, names}` refuses a second reviewer, who then reviews on
their own. The feature is read at every join, so a lapse never removes
anyone already editing.

**Enforcement:**
- `lib/alternera/editing/session.ex` — `editor_cap/2` on an `:edit` join
- `lib/alternera/review/session.ex` — `review_cap/2`
- `lib/alternera_web/live/pipelines_live/editor/session_bridge.ex` and
  `lib/alternera_web/live/tests_live/editor.ex` — join as watchers on
  `{:editor_cap, names}` and say who is editing

### `resources` — Fully gated (boot + live)

Resource packages (`docs/WRITING_RESOURCE_PLUGINS.md`): reference data such
as currencies and VAT codes, kept per tenant in the resource repo and read
in the UI, over the API and MCP, and from pipelines.

**Free tier:** the resource repo does not start, and no surface shows a
resource. Records written while licensed stay in the database, unread.

**Read at boot and live:** the repo starts only when the boot snapshot
includes the feature (`Alternera.Application.start_resource_repo/0`). Every
surface asks `Alternera.Resources.availability/0`, which needs the live
licence *and* a running repo. A key that gains the feature after boot
therefore leaves the node answering `{:error, :restart_needed}` (the
Resources page says "Restart needed") until it restarts; a key that loses
it closes every surface at once.

**Enforcement:**
- `lib/alternera/application.ex` — `start_resource_repo/0` (boot snapshot)
- `lib/alternera/resources.ex` — `availability/0`, `available?/0`
- `lib/alternera/resources/host.ex` — `available?/0`, which the resource
  SDK's `Checks.Available` reads: every resource's policies refuse create,
  read, update and generic actions without it; destroy is not refused
- `lib/alternera/plugins/plugin_host.ex` — `resource_get/3` and
  `resource_run/5` answer `{:error, :unlicensed}` (or `:restart_needed`),
  so a Resource lookup step fails with `resource_error` and Script's
  `resources` calls fail. The step itself is not gated: it can be saved,
  imported and offered in the picker
- `lib/alternera_web/feature_flag_routes.ex` — JSON:API resource routes
  hidden and left out of the OpenAPI document
- `lib/alternera_web/plugs/mcp_normalize_input.ex` — resource MCP tools
  not listed
- `lib/alternera_web/components/layouts.ex` — no Resources nav entry
- `lib/alternera_web/live/resources_live.ex`,
  `lib/alternera_web/workbench/resource_ui_item.ex` — a callout instead of
  the records; the Workbench tab is refused
- `lib/alternera_web/controllers/resource_export_controller.ex` and
  `lib/alternera/export_import/resource_records.ex` — export carries no
  records; import skips each file, saying the feature is not licensed
- `docs/user/resources.md` and resource packages' generated pages —
  `licensed: resources`

### `assistant` — Free (flag retained)

**Free by default** — `assistant` is listed in `@free_features`, so
`feature_enabled?(:assistant)` returns `true` without a licence. The gate is
kept so the feature can be re-gated by removing it from that list; a
`%{assistant: false}` features override turns it off.

**Free tier:** the whole assistant. The installation switch
(`SystemSettings.assistant_enabled?/0`) defaults to on and the coding agent
backend is on unless switched off, so an install whose machine has `claude`
on the `PATH` offers the sidebar to its super admins as soon as it starts,
an upgraded install included. The sidebar is super-admin only and checks the
`is_super_admin` flag, not the licensed `super_admin_bypass`.

**Enforcement (retained but currently open):** every check goes through
`Assistant.Availability.licensed?/0`.
- `lib/alternera/assistant/availability.ex` — `enabled?/0` (sidebar,
  `Assistant.Conversation` start)
- `lib/alternera_web/live/hooks/assistant_hook.ex` — `offered?/1`
- `lib/alternera/assistant/conversation_key.ex` — `mint/2` refuses with
  `:not_licensed`
- `lib/alternera_web/plugs/mcp_normalize_input.ex` — `gates/0` hides
  `assistant_permission`, `propose_form_values` and `propose_picture`
- `lib/alternera_web/live/admin_live.ex` — `assistant_page?/0` (the
  Assistant page for a super admin without `multi_user`)
- Regression tests: `test/alternera/assistant/availability_test.exs`,
  `test/alternera/licensing_test.exs`

## Enforcement audit — is each feature actually blocked?

A gate is only real if it blocks the functionality at the action/data layer.
Hiding a button or tab in the UI does **not** block the feature — LiveView events
can be pushed directly, and the MCP tools and HTTP controllers are separate entry
paths that never touch the UI. This section records, per feature, whether it is
blocked at a layer that covers **all** entry paths (LiveView events, `.heex`
templates, HTTP controllers, MCP tools, Ash policies, Oban workers).

**Audited 2026-07-23.** The audit found bypass routes in five of the
features still licensed today. **They were fixed the same day** (see
"Fixes applied" below); every feature is now enforced at the action/data layer,
covered by `test/alternera/licensing_enforcement_test.exs`. Verify against
code before relying on this — enforcement drifts.

> **`version_history` is read-gated at the data/tool layer.** Version-history
> *reads* are blocked across UI, MCP, and JSON:API (resource read policy + MCP
> tool guards); version *writes* (paper-trail) are intentionally bypassed so
> parent changes still persist on free tier. Covered by
> `licensing_enforcement_test.exs`. `Tenant.Version` is not exposed over JSON:API
> (global resource; UI + MCP only).

### Properly blocked (defense in depth — no leak)

| Feature | Enforcement layer that covers all paths |
|---|---|
| `super_admin_bypass` | `SuperAdminCheck` Ash policy on ~20 resources; all paths deny on free tier |
| `multi_user` | Single Ash `create` policy on `User`; MCP `create_user` routes through it (no `authorize?: false`) |
| `metrics` | Collector GenServer not started; all APIs funnel through `ensure_started/0` → `:disabled` |
| `environments` | `forbid_unless` on `Environment` writes and on setting a client's or site's `environment_id` (Saved aside); `VariableSubstitutor` reads no environment's variables and `RequestEnvironment` resolves none but Saved without it |

### Leaks found by the audit (now fixed)

| # | Feature | Leak (original) | Severity |
|---|---|---|---|
| 1 | `multi_tenant` | MCP `add_tenant_member` / `update_member_role` / `remove_tenant_member` ran with `authorize?: false` and no license check; MCP `switch_tenant` ungated (HTTP path *was* gated). No `FeatureEnabled` policy on `UserTenantMembership`. | HIGH |
| 2 | `test_staleness` | Two visible "Check Staleness" buttons (guarded only by `type == :mock`); `check_staleness` handler ungated → `CaseClauseError` on free tier; apply/dismiss candidate handlers ungated; no data-layer gate on `TestUpdateCandidate`. | HIGH |
| 3 | `rate_limiting` | MCP `update_tenant_rate_limits` ungated; `PATCH /api/system/tenants/:id` uses `authorize?: false` and accepted rate-limit fields — reachable by any User API key. | HIGH |
| 4 | `compiled_rules` (now `compiled_pipelines` and `compiled_tests`) | MCP `compile_rules` / `set_active_rule_version` / `deactivate_rules` ungated; `CompilationSupervisor.compile_tenant` choke point had no check. | MEDIUM |
| 5 | `compiled_clients` | LiveView `update_user_version` handler ungated (the version-pin MCP tools don't expose those fields, so no MCP vector). | MEDIUM |

### Fixes applied (2026-07-23)

Every leak is now closed with defense in depth — a data-layer/action-layer gate
plus a UI/handler gate. Regression tests live in
`test/alternera/licensing_enforcement_test.exs` (each flips one feature off
and asserts the enforcing path denies the operation, with a positive control).

**Design rule: reverting to the free-tier default is always allowed.** Every
gate only blocks moves *away from* the free-tier default. Moves *back to* it —
`rate_limit_enabled: false`, clearing a client
version pin (nil), removing a tenant member, deactivating compiled pipelines /
`activate_compiled_pipelines(null)`, disabling compiled tests — stay open with the
feature off, so a downgraded install is never locked into licensed settings it
can no longer change. "Free-tier default" = the Ash attribute default (every
install starts there); the comparison lives in
`Alternera.Licensing.sets_non_default?/3`.

**New reusable building blocks**
- `Alternera.Policies.ChangingAnyAttribute` — a policy condition that is true
  when a changeset changes **any** of a set of attributes *to a non-default
  value*. Needed because the built-in `changing_attributes/1` is **AND**
  semantics (true only when *all* listed attributes change), which is wrong for
  field-level license gating; the default-awareness implements the revert rule
  above. Atomic-update aware: on Ash 3 atomic updates the new value lives in
  `changeset.atomics` (as a cast literal), not `changeset.attributes` — a
  non-literal expression atomic can't be compared statically and conservatively
  counts as non-default. Used for the rate-limit, advanced-retention,
  staleness-tuning, masking-access and client-version field gates.
- `Alternera.Licensing.sets_non_default?/3` — true when a value differs from
  the attribute's declared default; shared by the Ash check and the two
  `authorize?: false` source-level gates.

**Data-layer (Ash policy) gates** — cover UI, MCP, and JSON:API paths that
authorize normally (all field-level gates apply only to non-default values, per
the revert rule above):
- `UserTenantMembership` create/update → `forbid_unless :multi_tenant`.
  `:destroy` is deliberately ungated (removal moves back toward single-user).
- `Tenant` `:update`/`:update_rate_limits` when a rate-limit field changes →
  `forbid_unless :rate_limiting`.
- `Client` create/update when a version-pin field changes →
  `forbid_unless :compiled_clients`.
- `TestUpdateCandidate` all actions → `forbid_unless :test_staleness`
  (`policy always()`). On reads this manifests as an empty result set (Ash
  filters unauthorized reads), which is still "blocked".

**Source-level gates** — for the two paths that use `authorize?: false` and so
skip Ash policies (both only gate non-default values, per the revert rule):
- `SystemController.update_tenant` (`PATCH /api/system/tenants/:id`) strips
  licensed settings fields set to non-default values when their feature is
  off (`strip_licensed_fields/1`). The streaming-bridge fields stay
  free.
- MCP `SettingsTools.do_update` (`gate_licensed_fields/2`, over
  `Tenant.strip_unlicensed_settings/1`) rejects `update_tenant_rate_limits`
  when a field is set to a non-default value, and on the other settings tools
  strips the licensed fields set to non-default values when their feature is
  off.
- MCP `AdminTools` add/update membership tools and `SessionTools.switch_tenant`
  gate on `:multi_tenant` explicitly (they run with `authorize?: false`);
  `remove_tenant_member` stays open.

**Choke-point / return-shape fixes**
- `CompilationSupervisor.compile_tenant/2` gates on `:compiled_pipelines` at the
  one choke point every compile path funnels through; MCP
  `activate_compiled_pipelines` gets an explicit guard when activating a version
  (activating `null` — back to interpreted — and `deactivate_compiled_pipelines`
  stay open).
- `TestStalenessChecker.perform/1` now returns `{:ok, %{skipped: true}}` instead
  of a bare `:ok` on free tier (fixes the manual-button `CaseClauseError`).

**UI/handler gates** (defense in depth on top of the above)
- Both "Check Staleness" buttons hidden via `:if feature_enabled?(:test_staleness)`;
  the `check_staleness` handler and all apply/dismiss candidate handlers (in both
  `tests_list_tab.ex` and `tests_live.ex`) gate early.
- The client `update_user_version` handler gates on `:compiled_clients`
  only when pinning a version (clearing the pin stays open).
- `tests_live.ex` `toggle_compiled_enabled` gates only the enabling direction;
  `users_tab.ex` `delete_member` is ungated (matches the destroy policy).

### Two systemic root causes

Most leaks traced to two shared patterns, not independent bugs:

1. **`SystemController.update_tenant` does `Tenant.update(..., authorize?: false)`**
   (`controllers/system_controller.ex`) with a broad field allowlist
   → it bypasses *every* Ash policy on the licensed settings fields, and is reachable by any tenant API key on the `:tenant_api`
   pipeline. Adding data-layer policies will **not** protect this path; it must
   strip gated fields explicitly on free tier (or stop bypassing authorization).
2. **`admin_tools.ex extract_context/1` passes `authorize?: false`**
   (`mcp/admin_tools.ex`) → all MCP membership tools skip data-layer policies
   entirely. This is what makes `multi_tenant` fully open over MCP.

Plus a structural gap (**since addressed** — see "Fixes applied" above): the audit
found **no `FeatureEnabled` policy on `Tenant`, `UserTenantMembership`, `Client`,
or `TestUpdateCandidate`** — those features were enforced only in LiveView/UI
handlers, which MCP and controllers bypass. The fix replicated the data-layer Ash
policy pattern already used by `multi_user`, and added explicit source-level strips/guards for the two
`authorize?: false` paths (`SystemController.update_tenant` and the MCP membership
tools) that Ash policies cannot cover.

## Sharp edges worth knowing

1. **`rate_limiting` enforcement ignores the license.** The checker reads only the
   tenant DB flag, so a tenant enabled while licensed (or via super-admin / system
   actor) is still rate-limited on free tier despite the hidden config card.
   Mitigated by the revert rule: setting `rate_limit_enabled: false` (and
   nil-ing thresholds) stays allowed on free tier through every surface.
2. **`compiled_clients` is effectively redundant.** It hides dropdowns that can
   only be populated by `compiled_pipelines` or `compiled_tests`; with no compiled versions there is
   nothing to pin.
3. **`:features` config key is shared** by both `Alternera.Licensing` overrides
   and the unrelated `Alternera.Features` toggle module — a namespace collision
   to be aware of when editing that config.
4. **`multi_user` enforcement depends on default domain authorization.** If anyone
   adds `authorize?: false` to the MCP `create_user` tool (as the membership tools
   already do), `multi_user` leaks instantly. Worth a regression test.
