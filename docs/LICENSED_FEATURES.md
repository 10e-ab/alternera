# Licensed Features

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
  — and only in the licensable edition: `config :alternera_proxy, :pro_edition`
  (`ALTERNERA_PROXY_PRO=true` in a release) says whether the installation may
  hold a licence at all. Without it `pro?/0` is `false`, a stored key is ignored
  (one warning at boot), `install_key/1` is refused, and the key form, the admin
  panel's License tab and the gated sections of the user guide are hidden.
  A key with a `features` list enables only those, through `feature_enabled?/1`,
  without making the installation PRO. Features that are supervisor children
  (the reverse proxy, metrics collection) read the boot snapshot and start on
  the next restart after a key is saved.
- **Central check:** `AlterneraProxy.Licensing.feature_enabled?/1`
  (`lib/alternera_proxy/licensing.ex`). Each feature reads
  `config :alternera_proxy, :features` per-feature and falls back to a default. On
  the free tier every feature returns `false` unless individually overridden —
  **except** `@free_features`, which fall back to `true` (enabled on free).
- **Free-by-default features:** `@free_features` in `lib/alternera_proxy/licensing.ex`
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
  `lib/alternera_proxy/licensing.ex`. `feature_enabled?/1` raises `ArgumentError`
  on unknown atoms.
- **Ash policy wrapper:** `AlterneraProxy.Policies.FeatureEnabled` — a `SimpleCheck`
  used as `forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :x}`.
- **Super-admin wrapper:** `AlterneraProxy.Policies.SuperAdminCheck` — returns true
  only if `actor.is_super_admin AND feature_enabled?(:super_admin_bypass)`.

> **Not the license system.** `AlterneraProxy.Features`
> (`lib/alternera_proxy/features.ex`) is a separate, plain on/off toggle set
> (`probes_enabled`, `scenarios_enabled`, `observatory_enabled`) read from the
> same `:features` config key. These are operational toggles, **not** licensing.
> The schedulers check licensing first, then `Features.*`.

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
| `compiled_proxy_users` | Control only | Per-proxy-user version-pinning dropdowns | Proxy users work; can't pin per-user versions |
| `protocol_bridging` | Control only | The bridging *restriction policy* dropdown | Unlimited bridging (`:any`); can't restrict pairs |
| `rate_limiting` | Config only | The Settings rate-limit card; enforcement engine is ungated | Can't configure → stays at disabled default |
| `scheduled_probes` | Automation only | The cron worker; manual runs are free | Run probes manually; no cron scheduling |
| `scheduled_scenarios` | Automation only | The cron worker; manual/webhook/API runs are free | Run scenarios manually/webhook/MCP; no cron |
| `scheduled_pipeline_tests` | Automation only | The cron worker; manual runs, auto-test and stored history are free | Run pipeline tests by hand; schedules are kept but not acted on |
| `pipeline_schedules` | Automation only | The schedule engine (`Pipelines.Schedules`): its coordinator starts no runner, and Run now (tab and MCP) is refused | Schedules can be saved, edited, exported and imported; none runs |
| `test_staleness` | Free detection | Kill switch for all staleness detection | Free: manual "Check Staleness" button + candidates + `update_available` |
| `advanced_staleness` | Automation + tuning | The hourly cron fan-out + tuning of the five `staleness_*` tenant settings | Manual staleness checks with the default tuning only; no background scanning |
| `metrics` | Fully gated | The collector engine (GenServer not started) + dashboard | No metrics collection, no Metrics tab |
| `variables` | Fully gated (management) | `Variable` Ash resource (create, read, update; destroy stays free) + UI + MCP | No managing variables or environments; stored ones keep resolving, since the run time reads them as the system |
| `reverse_proxy` | Fully gated | Reverse-site & server-cert writes (data-layer validation) + listeners (boot supervisor + SiteCache) | No reverse sites; listeners never serve inbound traffic |
| `secure_ingress` | Free (in `@free_features`) | TLS + client-certificate auth on the shared proxy port (`Proxy.SecureIngress`, `lib/alternera_proxy/proxy/secure_ingress.ex`); free so unlicensed installs are not pushed into sending `Proxy-Authorization` in cleartext | Free: TLS on the proxy port with password / IP / client-cert auth |
| `secure_relay` | Fully gated | The companion relay's channel auth: `Proxy.SecureIngress` withholds the `rpsr/1` ALPN token from its offer when unlicensed (`alpn_offer/0`, boot snapshot), and the handshake path refuses an `rpsr/1` channel as a second line of defence | A relay still connects over `http/1.1` (per-request auth, no channel identity or real-client attribution) |
| `version_history` | Read-gated (UI + MCP + JSON:API) | Reading paper-trail *version history* for settings, tests, and pipelines across every surface | History still recorded; UI hidden; MCP returns `feature_not_licensed`; JSON:API reads filter to empty |
| `auth_profiles` | Fully gated | Host-bound authorization profiles — UI tab, MCP tools, data-layer writes, and the runtime token path | No Authorization tab; MCP returns `feature_not_licensed`; writes forbidden; runtime applies no profile token (upstream auth stops) |
| `advanced_retention` | Config surface | Per-table retention, non-week partition intervals, cleanup-cadence tuning | Free: one weekly retention value (0–12, 0 = keep forever) for **all** tables + fixed 1h cleanup; the worker drives every table from it |
| `configuration_plugin` | Config surface + runtime | The Configuration step's proxy keys (`retry_policy`, `timeout_ms`, `protocol_preference` and the other twelve): adding or changing one, and applying it | The Configuration step itself and its `plugins` key (other plugins' settings) work as licensed; the editor shows the proxy keys read-only with a note; a stored step's proxy keys are kept and not applied (`call/3` passes on only `plugin_settings`); a write that adds or changes one is refused; import drops a step that sets one, with a warning |
| `masking_access` | Config surface + read path | The `view_unmasked` flag on a membership and on an API key, and the tenant setting `allow_filter_on_masked_data` | Masking works as before and administrators see recorded values; stored flags are kept but ignored; the search setting is ignored and every search matches stored values |
| `client_auth` | Config surface + runtime | Groups on proxy users and the `caller_group` pipeline condition that matches them (`Proxy.CallerGroups`), and the `caller_scope` condition on a token's scopes; API keys, trusted issuers and token subjects, where a proxy user may sign in, proxy users with no forward methods, the sign-in policy and methods of reverse sites, access blocks on pipelines, and usage plans: a rate and a quota per caller, assigned to proxy users, issuers and sites (data-layer policies, proxy-users and reverse-sites tabs, pipeline editor, MCP) | No groups, keys, issuers, subjects, sites, sign-in policy or access block can be set; stored ones can be cleared, keys and issuers turned off and deleted. Every caller has no groups, so a stored `caller_group` condition matches nothing. A stored sign-in policy, existing keys and stored access blocks keep working: a lapse does not open a protected API. No plan can be created, loosened or assigned; one can be tightened, unassigned and deleted, and stored plans keep limiting |
| `synchronized_store` | Config surface + runtime | A pipeline store's `kind: :synchronized` and its `on_unavailable` (`Pipelines.StoreConfig` policy, Stores tab, MCP `update_store_config`), and the routing of its keys to one owner node (`Store.Limits.mode/2`) | No store can be made synchronized; a stored one can be set back to local. A synchronized store whose licence lapses works as a local one at once: each node keeps its own entries |
| `persistent_store` | Config surface + runtime | A pipeline store's `kind: :persistent`, its `when_full` and `read_cache_ms` (`Pipelines.StoreConfig` policy, Stores tab, MCP `update_store_config`), the routing of its keys to the database (`Store.Limits.mode/2`) and the sweep of its expired rows | No store can be made persistent; a stored one can be set back to local, which deletes its rows. A persistent store whose licence lapses works as a local one at once; its rows stay unread |
| `scheduled_trust_updates` | Runtime | The scheduled download and apply of Mozilla's list of removed roots (`Workers.TrustedRootsUpdateChecker`), which flags or turns off the roots it names; the Daily/Weekly/Monthly choices on Admin → Trusted roots | The check does not run; a stored interval stays stored. Check for update, the removed-root policies, the root switches and the blocklists keep working |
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
- `lib/alternera_proxy/policies/super_admin_check.ex` — core Ash check
  (`bypass` in resource policies, e.g. `accounts/user.ex`)
- `lib/alternera_proxy_web/plugs/require_super_admin.ex` — `/admin` route plug
- `lib/alternera_proxy_web/live/admin_live.ex` — Admin LiveView mount
- `lib/alternera_proxy_web/ash_json_api_router.ex` — JSON:API cross-tenant access
- `lib/alternera_proxy_web/live_user_auth.ex` — LiveView tenant resolution
- `lib/alternera_proxy_web/components/layouts.ex` — top-nav Admin link
- `lib/alternera_proxy_web/live/tenant_show_live.ex` — tenant mgmt actions
- `lib/alternera_proxy_web/live/tenant_show/api_tab.ex` — super-admin API keys
- `lib/alternera_proxy_web/live/tenant_show/user_api_tab.ex` — Super Admin key role
- `lib/alternera_proxy_web/components/replay_modal.ex` — auth-profile mgmt path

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
- `lib/alternera_proxy/accounts/user.ex` —
  `policy action_type(:create)` with `forbid_unless {FeatureEnabled, feature: :multi_user}`
  (the data-layer gate)
- `lib/alternera_proxy_web/live/tenant_show_live.html.heex` — API & Integration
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
- `lib/alternera_proxy_web/live_user_auth.ex` — `licensed_tenants/1` truncates the
  `:user_tenants` switcher list to 1 (functional, but see below: nothing renders
  it on free tier)
- `lib/alternera_proxy_web/controllers/tenant_switch_controller.ex` — switch blocked
- `lib/alternera_proxy_web/components/layouts.ex` — tenant switcher hidden (UI only)
- `lib/alternera_proxy_web/live/tenant_show/users_tab.ex` — member CRUD events
- `lib/alternera_proxy_web/live/search/advanced_search_tab.ex` — `shared` flag forced false (control only)

### `compiled_pipelines` — Control only

Gates *compiling* pipelines into persisted, versioned compiled modules
(`AlterneraProxy.CompiledPipelines.Tenant<id>_v<N>`) and activating one. Does
**not** gate evaluation: `Pipelines.Evaluator` runs in compiled or interpreted
mode with no licence check, and pipelines still match and apply on the free
tier via the interpreted path.

**Free tier:** Pipelines run, always interpreted. Cannot compile or activate a
compiled version; the compilation bar on the Pipelines page is hidden unless a
version is still active, and switching back to interpreted mode stays open.
Deleting a stored version needs the feature on both the Pipelines and the
Tests page.

**Enforcement:**
- `lib/alternera_proxy/pipelines/compilation_supervisor.ex` —
  `compile_tenant/2` returns `{:error, :feature_not_enabled}` without the
  feature; every compile path (Pipelines page, MCP `compile_pipelines`, test
  controller) goes through it
- `lib/alternera_proxy/mcp/pipelines_tools.ex` —
  `ensure_compiled_pipelines_enabled!/1` on `activate_compiled_pipelines` with
  a version (activating `null` and `deactivate_compiled_pipelines` stay open)
- `lib/alternera_proxy_web/live/pipelines_live/index.ex` —
  `has_compile_permission?/2` ANDs the feature with the role;
  `set_active_version` refuses a non-nil version and `delete_version` refuses
  outright

### `compiled_tests` — Control only

Gates *compiling* mocks and spies into versioned modules and activating one,
on the Tests page. Does **not** gate evaluation: mocks and spies match and
answer on the free tier via the interpreted path. The gate lives only in the
LiveView; `AlterneraProxy.Testing` has no licence check of its own.

**Free tier:** Mocks and spies run, always interpreted. The compile panel is
hidden unless a compiled version is still active; disabling compiled mode and
activating no version stay open.

**Enforcement:**
- `lib/alternera_proxy_web/live/tests_live.ex` — `compiled_tests_licensed?/0`
  on `submit_compile`, enabling `toggle_compiled_enabled`, a non-nil
  `set_active_version`, `delete_version`, `download_source` and the compile
  modal
- `lib/alternera_proxy_web/live/tests_live.html.heex` — Compilation Controls
  panel hidden (`show_compile_panel?/2`)

### `compiled_proxy_users` — Control only

Gates only the per-proxy-user version-pinning selectors (assigning a specific
compiled mock, spy or pipeline version to an individual proxy user). Proxy-user
CRUD is ungated, and the per-user version attributes (`mock_version`,
`spy_version`, `compiled_pipelines_version`) are honored at runtime
unconditionally.

**Redundancy note:** the dropdown only appears when compiled versions exist, and
those can only be created via `compiled_pipelines` or `compiled_tests`. With no compiled versions there is
nothing to pin regardless, so this gate is largely secondary.

**Free tier:** Proxy users work normally; per-user compiled-version dropdowns
hidden.

**Enforcement:**
- `lib/alternera_proxy_web/live/tenant_show/proxy_users_tab.ex` — `has_any_versions?/2`
- `lib/alternera_proxy_web/live/tenant_show/proxy_users_tab.html.heex` — version dropdowns wrapped

### `client_auth` — Config surface + runtime

Client authentication (`docs/API_GATEWAY_AUTH_DESIGN.md`):
- `ProxyUser.groups`, names a tenant gives its proxy users, and the
  `caller_group` pipeline condition that holds when the request's proxy user
  is in a named group, and the `caller_scope` condition that holds when the
  token the request signed in with carries a named scope;
- API keys (`Accounts.ProxyUserApiKey`) a proxy user signs in with at a
  reverse site, the sites it may sign in at (`ProxyUser.all_reverse_sites`,
  `ProxyUser.reverse_site_ids`), and a proxy user with no forward-proxy
  methods, which signs in only that way;
- trusted issuers (`Accounts.TrustedIssuer`), identity providers whose JWTs
  a reverse site may sign callers in with, and the token subjects mapped to
  proxy users (`Accounts.ProxyUserJwtSubject`);
- a reverse site's sign-in policy (`ReverseSite.sign_in`: `open`, `optional`,
  `required`), its methods (`sign_in_methods`: `api_key`, `jwt`,
  `client_certificate`), the header it reads the key from (`api_key_header`)
  and the issuers it trusts (`trusted_issuer_ids`), obeyed per request by
  `Proxy.ReverseSignIn`;
- a pipeline's access block (`Pipeline.access_groups`,
  `Pipeline.access_proxy_users`, `Pipeline.access_scopes`), checked by
  `Pipelines.Access` when the pipeline is picked: a caller it does not allow
  gets 403 `forbidden`.
- the Assert caller pipeline step (`Plugins.AssertCaller`), which tells an
  upstream who the caller is in a JWT the tenant signs
  (`Proxy.CallerAssertion`), and a reverse site that passes a token that
  signed in on to the upstream (`ReverseSite.pass_token_upstream`).
- usage plans (`Accounts.UsagePlan`): a rate (requests per period, with a
  burst) and a quota (requests per calendar day or month in UTC) per
  caller, assigned to a proxy user (`ProxyUser.usage_plan_id`), to an
  issuer's callers that map to no proxy user
  (`TrustedIssuer.unmapped_usage_plan_id`), and to a reverse site's
  signed-in and anonymous callers (`ReverseSite.default_usage_plan_id`,
  `ReverseSite.anonymous_usage_plan_id`), with the site's
  `rate_limit_fields` that tell callers their limits
  (`Proxy.CallerLimits`).

**Free tier:** proxy users and reverse sites work as before. Setting non-empty
groups, sites, all sites, no forward methods, a sign-in policy other than open,
sign-in methods, a key header, trusted issuers or passing tokens on on a
site is forbidden, and
so are creating a key, an issuer or a subject mapping, changing what an issuer
trusts and setting a pipeline's access block; clearing stored values stays
allowed, and keys and issuers can still be turned off and deleted, so a lapsed
install is not locked into them. At run time every caller has no groups, so a
stored `caller_group` condition matches nothing (and a negated one everything)
from the next request on, and a token caller with no proxy user has none
either. A stored `caller_scope` condition keeps reading the scopes of the
tokens that still sign in. A stored sign-in policy keeps applying and existing credentials keep
signing in: a lapse must not open an API that asked callers to sign
in. A stored access block keeps applying for the same reason; with no groups,
one by groups refuses every caller until it is cleared. The condition editor
offers neither caller type; a stored one still renders. A stored Assert caller step
is kept but not applied, as any step of an unlicensed plugin; the tenant's
signing key stays published and can still be rotated, so an exposed key can
always be replaced. No usage plan can be created or loosened (a higher
rate or burst, a larger quota, a day quota turned into a month one, a limit
removed) and none assigned; a plan can be tightened, renamed, unassigned and
deleted, and a stored plan keeps limiting its callers, so a lapse lifts no
limit.

**Enforcement:**
- `lib/alternera_proxy/accounts/usage_plan.ex` — `forbid_unless
  :client_auth` on create, and on an update that loosens the plan
  (`Policies.LoosensUsagePlan`); destroy is free
- `lib/alternera_proxy/mcp/usage_plan_tools.ex` — the same checks, as the
  MCP tools run without authorization
- `lib/alternera_proxy/accounts/proxy_user.ex` — policy on `:groups`,
  `:all_reverse_sites`, `:reverse_site_ids` and `:usage_plan_id` via `ChangingAnyAttribute`,
  `forbid_unless :client_auth`
- `lib/alternera_proxy/accounts/proxy_user_api_key.ex` — `forbid_unless
  :client_auth` on create; update and destroy are free
- `lib/alternera_proxy/accounts/trusted_issuer.ex` — policy on what it
  trusts and `:unmapped_usage_plan_id` via `ChangingAnyAttribute`; name,
  active and destroy are free
- `lib/alternera_proxy/accounts/proxy_user_jwt_subject.ex` — `forbid_unless
  :client_auth` on create; destroy is free
- `lib/alternera_proxy/proxy/reverse_site.ex` — policy on `:sign_in`,
  `:sign_in_methods`, `:api_key_header`, `:trusted_issuer_ids`,
  `:pass_token_upstream`, `:default_usage_plan_id`,
  `:anonymous_usage_plan_id` and `:rate_limit_fields` via
  `ChangingAnyAttribute`
- `lib/alternera_proxy/plugins/assert_caller.ex` — `feature: :client_auth`,
  so the runner does not call it and the editor does not offer it without
  the feature
- `lib/alternera_proxy/pipelines/pipeline.ex` — policy on `:access_groups`,
  `:access_proxy_users` and `:access_scopes` via `ChangingAnyAttribute` (the MCP pipeline tools
  run with the actor, so the policy applies there too)
- `lib/alternera_proxy/mcp/admin_tools.ex` (`client_auth_gate/2`, the
  API-key, trusted-issuer and subject tools) and `lib/alternera_proxy/mcp/reverse_proxy_tools.ex` — the
  MCP tools run without authorization, so they check the feature themselves
- `lib/alternera_proxy/proxy/caller_groups.ex` — `groups_for/1` answers `[]`
  without the feature, as `Proxy.JwtSignIn` does for an unmapped caller's
  token groups
- `lib/alternera_proxy_web/components/condition_editor.ex` —
  `caller_offered?/0`
- `lib/alternera_proxy_web/live/tenant_show/proxy_users_tab.ex` — the groups
  field

### `protocol_bridging` — Control only

Gates the **Protocol Bridging policy** selector — restricting which HTTP-version
pairings may bridge (`:any` / `:same_only` / `:upgrade_only` / `:explicit`). The
bridging *engine* is free: the "H2 → H1 / H1 → H2 Streaming Bridge" Auto/Force
toggles and "Bridge Refusal Action" are **not** gated. `BridgePolicy` defaults to
`:any` (no restriction), so free tier bridges every combination.

**Free tier:** Unlimited bridging; the policy selector that would restrict
version-pairs is hidden.

**Enforcement:**
- `lib/alternera_proxy_web/live/tenant_show/settings_tab.ex` — save gated on the feature
- `lib/alternera_proxy_web/live/tenant_show/settings_tab.html.heex` — policy selector / display hidden
- Policy evaluated in `lib/alternera_proxy/proxy/bridge_policy.ex` (`:any` short-circuits to `:ok`)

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
- `lib/alternera_proxy_web/live/tenant_show/settings_tab.ex` — `section_feature_enabled?("rate_limits")`
- `lib/alternera_proxy_web/live/tenant_show/settings_tab.ex` — edit/save blocked
- `lib/alternera_proxy_web/live/tenant_show/settings_tab.html.heex` — settings card hidden
- Enforcement (ungated): `lib/alternera_proxy/rate_limiting/rate_limit_checker.ex`

### `scheduled_probes` — Automation only

Gates the `ProbeScheduler` Oban worker (runs every minute to enqueue due,
schedule-enabled probe tests). When disabled, `perform/1` returns `:ok`
immediately. Manual probe execution is **not** gated — the UI "run" handlers call
`ProbeExecutor.execute/…` directly.

**Free tier:** Create and run probe tests manually on demand; `schedule_enabled` /
cron settings are never acted on.

**Enforcement:**
- `lib/alternera_proxy/workers/probe_scheduler.ex` — worker `perform/1` gate
- Ungated manual runs: `lib/alternera_proxy_web/live/tests_live.ex`,
  `lib/alternera_proxy_web/live/tests/tests_list_tab.ex`

### `scheduled_pipeline_tests` — Automation only

Gates the `PipelineTestScheduler` Oban worker (spec 067), which runs every
minute and runs the pipeline tests of each due, enabled
`PipelineTestSchedule` (one pipeline or a node of the Pipelines tree),
storing each run with `trigger: :schedule`. Disabled → `perform/1` returns
`:ok` and skips. Saving, running by hand (the editor, Run all tests, a tree
node), auto-test, the review, the stored history and setting a schedule are
**not** gated.

**Free tier:** Everything about pipeline tests except the schedule acting.

**Enforcement:**
- `lib/alternera_proxy/workers/pipeline_test_scheduler.ex` — worker `perform/1` gate

### `pipeline_schedules` — Automation only

Gates the running of pipeline schedules (`Pipelines.Schedule`): a
pipeline run on a cron expression, at an interval, or continuously as a
queue consumer. Unlicensed, `Schedules.running?/0` is false, so every
node's `Schedules.Coordinator` stops its runners and starts none, and
`Schedules.run_now/1` refuses. Saving, editing, deleting, switching a
schedule on, exporting, importing and releasing it are **not** gated: a
lapse stops the runs, and they start again when the licence returns.

**Free tier:** Schedules are kept and editable; none runs.

**Enforcement:**
- `lib/alternera_proxy/pipelines/schedules.ex` — `running?/0`, `run_now/1`
- `lib/alternera_proxy/pipelines/schedules/coordinator.ex` — reconcile wants no runner while not running
- `lib/alternera_proxy_web/live/pipelines_live/schedules_tab.ex` — Run now refused with a reason

### `scheduled_scenarios` — Automation only

Gates the `ScenarioScheduler` Oban worker (enqueues cron-scheduled scenarios).
Disabled → `perform/1` returns `:ok` and skips. Manual, webhook, and API/MCP
scenario execution are **not** gated.

**Free tier:** Build and run scenarios manually, via webhook, and via the API/MCP
`run_scenario` tool. Only cron-based recurring execution is withheld.

**Enforcement:**
- `lib/alternera_proxy/workers/scenario_scheduler.ex` — worker `perform/1` gate
- Ungated runs: `lib/alternera_proxy_web/live/tests/scenarios_tab.ex` (manual),
  `lib/alternera_proxy_web/controllers/webhook_controller.ex` (webhook),
  `lib/alternera_proxy/mcp/testing_tools.ex` (MCP)

### `test_staleness` — Free detection, PRO scheduled scan

**On-demand detection is free** — `test_staleness` is listed in `@free_features`,
so `feature_enabled?(:test_staleness)` returns `true` even without a PRO license.
The manual "Check Staleness" button, the `TestUpdateCandidate` create/read/apply/
dismiss workflow, and the `update_available` flags all work on the free tier. An
explicit `config :alternera_proxy, :features, %{test_staleness: false}` override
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
- `lib/alternera_proxy/workers/test_staleness_checker.ex` — `perform/1` top gate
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
- `lib/alternera_proxy/proxy/recording_and_cleanup_supervisor.ex` —
  `feature_enabled_at_boot?(:metrics)`; collector not started when false
- `lib/alternera_proxy/telemetry/performance_metrics.ex` — `enabled?/0` +
  `ensure_started/0` short-circuit all APIs
- `lib/alternera_proxy_web/live/proxy_monitor_live.ex` —
  `:performance_metrics_enabled` assign; Metrics tab hidden when false

**Modules behind the gate** (feature 033 reworked all of them — see
the Metrics section of [the internals guide's Observability chapter](internals/chapters/observability.adoc)):
- `AlterneraProxy.Telemetry.PerformanceMetrics` — the aggregator. Its
  `subscribed_events/0` is the exhaustive telemetry contract.
- `AlterneraProxy.Telemetry.PerformanceMetricSnapshot` — per-tenant per-minute
  rows, LIST-partitioned by tenant, subject to `performance_metrics_retention`.
- `AlterneraProxy.Telemetry.SystemMetricSnapshot` — installation-global
  per-minute rows (one per node), pruned by the installation retention default
  in `Workers.DataCleanupWorker`.
- `AlterneraProxyWeb.Live.ProxyMonitor.MetricsTab` — the dashboard.

### `variables` — Fully gated

Gates the Variables/Environments feature at the data layer. A policy with
`forbid_unless {FeatureEnabled, feature: :variables}` precedes the role
policies on the `Variable` resource for create, read and update, so disabling
the feature forbids those for every non-bypass actor. Destroy is never gated,
so a lapsed installation can still remove what it holds. Bypasses
(AshAuthentication interaction, `SuperAdminCheck`, system actors) are exempt.

The substitution primitive (`Testing.VariableSubstitutor`) is not itself
licensed and reads as the system actor, which the bypass covers. Variables
already stored therefore keep resolving `{{VAR}}` on live traffic after a
lapse; only managing them stops. This follows the rule below that a downgraded
installation is never locked out of what it already runs.

**Free tier:** No Variables tab, no environment selectors in the test editor or
scenarios; the `Variable` Ash resource and variable MCP tools are fully forbidden
for normal actors.

**Enforcement:**
- `lib/alternera_proxy/testing/variable.ex` — top-level `forbid_unless` policy (the real gate)
- `lib/alternera_proxy/mcp/admin_tools.ex` — MCP variable tools
- UI (on top of the data gate):
  `lib/alternera_proxy_web/live/tenant_show_live.html.heex`,
  `lib/alternera_proxy_web/live/tests_live/editor.ex`,
  `lib/alternera_proxy_web/live/tests/scenarios_tab.ex`

### `reverse_proxy` — Fully gated

Gates the entire Reverse Proxy feature (inbound traffic recording). This is the
second of **four** independent gate layers, all of which must hold for a reverse
site to be served: (1) installation flag `config :alternera_proxy, :reverse_proxy,
enabled:` (boot-time), (2) this Licensing gate, (3) tenant `reverse_proxy_enabled`
(+ `max_reverse_sites`), (4) site `enabled`. `SiteCache.effective?/1` materializes
a vhost row only when all four are true.

Enforced at two layers, both below the UI: the **data layer** (an Ash *validation*
that runs during changeset build, before authorization, so it holds for
super-admin/system actors and under `authorize?: false`) and at **runtime ingress**
(the reverse-proxy supervisor and both listeners are omitted from the app tree at
boot when unlicensed; even if running, the SiteCache loader refuses to populate
vhost rows). Reverting toward the free-tier shape is *not* exempted here — even
`disable`/`destroy` of a reverse site are gated (a downgraded install can't touch
existing sites; nothing serves them anyway because the listeners are gone).

**Free tier:** No reverse sites can be created/updated/enabled/disabled/destroyed;
no server certificates can be created/updated/destroyed; the tenant-level
`reverse_proxy_enabled` flag cannot be turned on; the listener ports never open and
no inbound traffic is recorded.

**Enforcement:**
- `lib/alternera_proxy/proxy/reverse_site/validations/feature_licensed.ex` —
  data-layer validation on `ReverseSite` `create`/`update`/`enable`/`disable`/
  `destroy` (raises `ReverseSite.Errors.FeatureNotLicensed`, JSON:API 403); plus a
  redundant `forbid_unless {FeatureEnabled, feature: :reverse_proxy}` policy at
  `lib/alternera_proxy/proxy/reverse_site.ex`
- `lib/alternera_proxy/ssl/server_certificate.ex` — `ServerCertificate`
  create/update/destroy policy `forbid_unless {FeatureEnabled, feature: :reverse_proxy}`,
  error overridden to `SSL.Errors.FeatureNotLicensed`
- `lib/alternera_proxy/accounts/tenant.ex` — `update_reverse_proxy` blocks
  turning `reverse_proxy_enabled` on (turning off stays allowed)
- `lib/alternera_proxy/reverse_proxy/supervisor.ex` —
  `feature_enabled_at_boot?`; supervisor + both listeners not started when unlicensed
- `lib/alternera_proxy/proxy/site_cache.ex` — loader skips the DB
  and `effective?/1` ANDs the license into every materialized vhost row
- MCP: `lib/alternera_proxy/mcp/reverse_proxy_tools.ex`
  (`require_reverse_proxy_license/0` for cert writes; site writes gated via the
  resource validation), `lib/alternera_proxy/mcp/settings_tools.ex`
  (`update_tenant_reverse_proxy` routes through the gated tenant action)
- UI (on top of the data gate): the tenant-admin **Reverse Sites** tab (slot +
  content branch) is hidden on the free tier via
  `:if feature_enabled?(:reverse_proxy)` in
  `lib/alternera_proxy_web/live/tenant_show_live.html.heex`. That tab renders both
  the site list and the **Server Certificates** section, whose components carry
  their own write-control gating in
  `lib/alternera_proxy_web/live/tenant_show/reverse_sites_tab.ex` and
  `lib/alternera_proxy_web/live/tenant_show/server_certificates_tab.ex`
  (`assign(:licensed, ...)` in `update/2` plus `guard_licensed/2`)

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
`AlterneraProxy.PaperTrail.VersionJsonApi` (the `bypass action_type([:create,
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
  unauthorized reads — the same "blocked" shape as the `variables` /
  `TestUpdateCandidate` read gates); a get-by-id 404s.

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
  - `lib/alternera_proxy/paper_trail/version_json_api.ex` — mixin injecting the
    `json_api` routes + the `version_history` read policy (`authorize_if
    {FeatureEnabled, feature: :version_history}`) and the write bypass; wired via
    `version_extensions`/`mixin` in the `paper_trail` blocks of
    `lib/alternera_proxy/testing/test.ex` and
    `lib/alternera_proxy/pipelines/pipeline.ex`
  - `lib/alternera_proxy/mcp/version_tools.ex` — the four version-read tools gate on
    `version_history_licensed?/0`
- UI (defense in depth):
  - `lib/alternera_proxy_web/live/tenant_show_live.html.heex` — History `<:tab>` slot
    + content branch
  - `lib/alternera_proxy_web/live/tests/tests_list_tab.{html.heex,ex}` — all three
    per-test history buttons
  - `lib/alternera_proxy_web/live/tests_live.{ex,html.heex}` — the `:history` route
    handler (redirects) + the history modal render
  - `lib/alternera_proxy_web/live/tests_live/editor.html.heex` and
    `lib/alternera_proxy_web/live/pipelines_live/editor.ex` — editor toggles +
    panels
- Regression tests: `test/alternera_proxy/licensing_enforcement_test.exs`
  (`describe "version_history"`) — read blocked when off, readable when on, and
  paper-trail writes still succeed when off

### `auth_profiles` — Fully gated

Gates **host-bound authorization profiles** (`Testing.AuthProfile`) — per-host
upstream credentials (static token / OAuth2) that the proxy injects on matching
requests. This is a **full** gate: every management surface is blocked *and* the
runtime stops applying profiles, so on the free tier the feature does nothing.

Unlike most gates, this one intentionally **does** cut the runtime path — a
free-tier tenant that already had profiles configured stops getting the injected
upstream token (their upstream auth will fail). That was an explicit product
decision; it is not a revert-safe gate in the usual sense.

**Free tier:**
- **UI:** the tenant-admin **Authorization** tab is hidden (slot + content branch).
- **MCP:** all seven tools (`list/get/create/update/delete_auth_profile`,
  `set/fetch_auth_profile_token`) return `feature_not_licensed`.
- **Data layer:** every authorized `AuthProfile` action is forbidden (top-level
  `forbid_unless` policy, after the AshAuthentication/super-admin/system bypasses).
- **Runtime:** `AuthHostMatcher.match_url/2` returns `:nomatch` before touching the
  DB/cache, so the forward proxy, probes, and replay inject **no** profile token.

**Enforcement:**
- `lib/alternera_proxy/testing/auth_profile.ex` — top-level `policy always()`
  `forbid_unless {FeatureEnabled, feature: :auth_profiles}` (+ load-bearing
  `authorize_if always()`, per the Variable read-semantics note)
- `lib/alternera_proxy/testing/auth_host_matcher.ex` — `match_url/2` short-circuits to
  `:nomatch` when the feature is off (the runtime path runs `authorize?: false`,
  so the resource policy above does not cover it — this does)
- `lib/alternera_proxy/mcp/admin_tools.ex` — the two auth-profile MCP policies
  `forbid_unless` the feature (tools run `authorize?: false`, so gate explicitly)
- `lib/alternera_proxy_web/live/tenant_show_live.html.heex` — Authorization `<:tab>`
  slot + content branch gated
- Regression tests: `test/alternera_proxy/licensing_enforcement_test.exs`
  (`describe "auth_profiles"`) — data-layer create, MCP create, and runtime matcher

### `advanced_retention` — Config surface

Gates the *advanced* retention configuration; basic retention stays free. A
config-surface gate like `rate_limiting` — the cleanup engine is never gated,
only which knobs a tenant may turn.

**Free tier:** one retention value — `http_exchanges_retention`, in **weeks**,
**0–12** (0 = keep forever) — applied to **every** table. The partition interval
is fixed at weekly and the cleanup cadence at 1h. The Storage tab shows a single
"Retention (weeks, 0 = keep forever)" input.

**Pro:** per-table retention overrides, non-week partition intervals
(day/month), and a tunable `cleanup_interval_hours`.

`compiled_versions_to_keep` (compiled pipeline/mock/spy versions kept per kind by
`DataCleanupWorker` → `CompiledVersionPruner`; the active and any
proxy-user-pinned versions are always kept; 0 = keep all) is a storage cap and
is **not** gated.

Uniformity is enforced by the **worker**, not by forcing all columns equal: when
`:advanced_retention` is off, `PartitionCleanupWorker.get_retention/3` reads
`http_exchanges_retention` for every table and ignores the per-table columns —
so a downgraded pro tenant's leftover per-table values simply never take effect
(nothing is clamped or dropped; non-destructive). `0` short-circuits cleanup for
that table (keep forever), and nothing else removes its rows.

**Enforcement:**
- Data layer: `lib/alternera_proxy/accounts/tenant.ex` — `ChangingAnyAttribute +
  FeatureEnabled(:advanced_retention)` policy over `@advanced_retention_fields`
  (the 8 non-`http_exchanges` per-table fields + `partition_interval` +
  `cleanup_interval_hours`); reverting a field to default stays allowed. The
  `min: 1 → 0` change lives on the 9 retention attributes + `Defaults`/runtime
  config (0 = keep forever; negatives still rejected).
- MCP: `lib/alternera_proxy/mcp/settings_tools.ex` — `gate_licensed_fields(attrs,
  :update_retention)` strips the gated per-table + cleanup fields (keeps
  `http_exchanges_retention` + `compiled_versions_to_keep`).
- Runtime: `lib/alternera_proxy/workers/partition_cleanup_worker.ex` —
  `get_retention/3` (canonical value when unlicensed), the `retention_value <= 0`
  skip, and `check_cleanup_interval/2` (fixed 1h cadence when unlicensed).
- UI: `lib/alternera_proxy_web/live/tenant_show/storage_tab.{ex,html.heex}` —
  free single-input mode + read-only single value; the save handler writes only
  `http_exchanges_retention` on free.
- Regression tests: `test/alternera_proxy/licensing_enforcement_test.exs`
  (`describe "advanced_retention"`).

### `configuration_plugin` — Config surface + runtime

Gates the proxy keys of the Configuration plugin
(`AlterneraProxy.Plugins.Configuration`, id `configuration`): the fifteen
settings read by `Plugins.Configuration.Overrides` (`retry_policy`,
`timeout_ms`, `protocol_preference`, `spool_threshold_bytes`, the recording,
redaction and `error_detail` keys), which replace or add to tenant settings
for the requests the pipeline matches. The plugin itself is in every
edition: it declares no `feature:`, and each proxy key's schema field
carries `feature: :configuration_plugin` instead. Its `plugins` key (other
plugins' settings by match) carries none, so a plugin that needs a key is
usable in every edition that ships it. Pipelines themselves (matching and
the other plugins) stay free.

**Free tier:** the Add step picker offers Configuration. The editor
(`ConfigurationEditor`) shows the proxy keys read-only in a disabled
fieldset under a licence note and ignores a change to one; its Plugin
settings group stays editable. On the request path `Plugins.Configuration.call/3`
passes on only the `plugin_settings` directive and names the proxy keys it
left in its summary (`unlicensed`), so the forwarders get none of them.

**Licensed:** every key is editable; each step's values become directives,
`Runner.merge_directives/1` merges them in cascade order across the matched
pipelines, the last to set a key winning (the innermost; the redaction lists
are unioned), and the forwarders apply the result per request.

**Enforcement:**
- Data layer: `Pipelines.FlowCheck` (run by
  `lib/alternera_proxy/pipelines/changes/validate_sections.ex` on every
  pipeline write: editor, JSON:API, MCP `create_pipeline` /
  `update_pipeline`, import) refuses a step that sets a field whose own
  `feature:` is off (`StepKinds.unlicensed_values/2`) unless a stored step of
  the plugin sets the same values, so a downgraded install can keep a
  step's proxy keys while changing its `plugins`, or remove them, but not
  add or change one.
- Import: `lib/alternera_proxy/export_import/importer.ex` drops a step that
  sets an unlicensed field and the preview warns about each
  (`unlicensed_step_warnings/1`).
- Runtime: `Plugins.Configuration.call/3` checks
  `Licensing.feature_enabled?(:configuration_plugin)` on every call. The
  forwarders (`H1PoolForwarder`, `H2HolderCodec`) read only the merged
  directives.
- UI: `lib/alternera_proxy_web/live/pipelines_live/plugins/configuration_editor.ex`.
- Regression tests: `test/alternera_proxy/pipelines/flow_check_licensed_fields_test.exs`,
  `test/alternera_proxy/plugins/configuration_test.exs` (`describe "licensing"`),
  `test/alternera_proxy/pipelines/runner_test.exs`,
  `test/alternera_proxy_web/live/pipelines_live/editor_configuration_plugin_settings_test.exs`,
  and the forwarder-level
  `test/alternera_proxy/proxy/streaming/h1_pool_forwarder_overrides_test.exs` /
  `h2_holder_codec_overrides_test.exs`.

### `masking_access` — Config surface + read path

Masking itself is free: the mask lists, masking on every surface and the
administrator's view of recorded values (`AlterneraProxy.MaskingAccess`).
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

A synchronized pipeline store (`docs/SYNCHRONIZED_STORE_DESIGN.md`): one
owner node per key across the cluster, so a counter or a seen-list holds for
every node.

**Free tier:** stores are local. A store set to synchronized before a lapse
is routed as local from the next call (`Store.Limits.mode/2` reads the
feature), and can be set back to local; its `on_unavailable` is ignored.

**Enforcement:**
- `lib/alternera_proxy/pipelines/store_config.ex` — policy
  `forbid_unless :synchronized_store` on a create or update that sets `kind`
  to `:synchronized` (`Policies.ChangingAttributeTo`) or `on_unavailable`
  away from its default
- `lib/alternera_proxy/pipelines/store/limits.ex` — `mode/2` answers `:local`
  without the feature
- `lib/alternera_proxy/mcp/store_tools.ex` — `kind_licensed/1`, since
  the tools may run as the system actor
- `lib/alternera_proxy_web/live/pipelines_live/stores_tab.ex` — the
  non-default choices are disabled, with a notice, and refused on submit

### `persistent_store` — Config surface + runtime

A persistent pipeline store (`docs/PERSISTENT_STORE_DESIGN.md`): its entries
are rows of `pipeline_store_entries`, shared by every node and kept through
restarts.

**Free tier:** stores are local. A store set to persistent before a lapse is
routed as local from the next call (`Store.Limits.mode/2` reads the
feature); its rows stay in the database, unread, until it is persistent
again, and setting it back to local deletes them. The sweeper stops
deleting expired rows while the feature is off.

**Enforcement:**
- `lib/alternera_proxy/pipelines/store_config.ex` — policy
  `forbid_unless :persistent_store` on a create or update that sets `kind`
  to `:persistent` (`Policies.ChangingAttributeTo`) or `when_full` or
  `read_cache_ms` away from its default
- `lib/alternera_proxy/pipelines/store/limits.ex` — `mode/2` answers `:local`
  without the feature
- `lib/alternera_proxy/pipelines/store/sweeper.ex` — expired rows are
  deleted only with the feature
- `lib/alternera_proxy/mcp/store_tools.ex` — `kind_licensed/1`, since the
  tools may run as the system actor
- `lib/alternera_proxy_web/live/pipelines_live/stores_tab.ex` — the
  persistent choices are disabled, with a notice, and refused on submit


### `scheduled_trust_updates` — Runtime

The scheduled check of Mozilla's list of removed roots against the host's
root store (`AlterneraProxy.SSL.TrustStore`): a list naming a root not
marked yet is applied, and the roots it names are flagged or turned off
as the installation's and each tenant's removed-root policy says.

**Free tier:** the roots are still managed by hand: they can be turned
off or removed, certificates blocked, the removed-root policies set, and
**Check for update** downloads and applies Mozilla's list on demand. Only
the schedule is gated.

**Enforcement:**
- `lib/alternera_proxy/workers/trusted_roots_update_checker.ex` — `run/2`
  returns `:not_licensed` without the feature
- `lib/alternera_proxy_web/live/admin/trusted_roots_tab.ex` — the
  Daily/Weekly/Monthly segments are disabled, with a note, and refused on
  submit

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
- `lib/alternera_proxy/assistant/availability.ex` — `enabled?/0` (sidebar,
  `Assistant.Conversation` start)
- `lib/alternera_proxy_web/live/hooks/assistant_hook.ex` — `offered?/1`
- `lib/alternera_proxy/assistant/conversation_key.ex` — `mint/2` refuses with
  `:not_licensed`
- `lib/alternera_proxy_web/plugs/mcp_normalize_input.ex` — `gates/0` hides
  `assistant_permission` and `propose_form_values`
- `lib/alternera_proxy_web/live/admin_live.ex` — `assistant_page?/0` (the
  Assistant page for a super admin without `multi_user`)
- Regression tests: `test/alternera_proxy/assistant/availability_test.exs`,
  `test/alternera_proxy/licensing_test.exs`

## Enforcement audit — is each feature actually blocked?

A gate is only real if it blocks the functionality at the action/data layer.
Hiding a button or tab in the UI does **not** block the feature — LiveView events
can be pushed directly, and the MCP tools and HTTP controllers are separate entry
paths that never touch the UI. This section records, per feature, whether it is
blocked at a layer that covers **all** entry paths (LiveView events, `.heex`
templates, HTTP controllers, MCP tools, Ash policies, Oban workers).

**Audited 2026-07-23.** The audit originally found 6 of 12 features properly
blocked and 6 with bypass routes. **All 6 leaks were fixed the same day** (see
"Fixes applied" below); every feature is now enforced at the action/data layer,
covered by `test/alternera_proxy/licensing_enforcement_test.exs`. Verify against
code before relying on this — enforcement drifts.

> **`reverse_proxy` postdates this audit.** It landed with feature 026 (merged
> 2026-07-25) and was designed with data-layer + boot-ingress enforcement from the
> start, so it was never one of the 12 audited features. It is listed as properly
> blocked below; verify against code as with the rest.

> **`configuration_plugin` postdates this audit.** It landed 2026-09-12 as
> `rule_overrides` (now `configuration_plugin`) with data-layer enforcement from
> the start. Since 2026-11-12 it gates the step's proxy keys, not the step:
> `Pipelines.FlowCheck` runs on every pipeline write (editor, JSON:API, MCP,
> importer), so a proxy key cannot be added or changed without the feature,
> and `Plugins.Configuration.call/3` does not pass a stored one on. Covered
> by `test/alternera_proxy/pipelines/flow_check_licensed_fields_test.exs`,
> `test/alternera_proxy/plugins/configuration_test.exs` and the forwarder
> override tests; verify against code as with the rest.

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
| `variables` | Top-level `forbid_unless` Ash policy on `Variable` blocks all actions incl. read |
| `scheduled_probes` | Oban worker gate blocks cron cleanly (manual execution intentionally free) |
| `scheduled_scenarios` | Oban worker gate blocks cron cleanly (manual/webhook/API intentionally free) |
| `scheduled_pipeline_tests` | Oban worker gate blocks cron cleanly (manual runs, auto-test and setting a schedule intentionally free) |
| `reverse_proxy` | Data-layer validation on all `ReverseSite` writes (runs pre-auth, under `authorize?: false`) + `ServerCertificate` policy; listeners omitted at boot / SiteCache refuses vhost rows |
| `configuration_plugin` | `Pipelines.FlowCheck` on every pipeline write refuses a new or changed proxy key (a field with `feature: :configuration_plugin`) + `Plugins.Configuration.call/3` passes on only `plugin_settings` on the request path |

### Leaks found by the audit (now fixed)

| # | Feature | Leak (original) | Severity |
|---|---|---|---|
| 1 | `multi_tenant` | MCP `add_tenant_member` / `update_member_role` / `remove_tenant_member` ran with `authorize?: false` and no license check; MCP `switch_tenant` ungated (HTTP path *was* gated). No `FeatureEnabled` policy on `UserTenantMembership`. | HIGH |
| 2 | `test_staleness` | Two visible "Check Staleness" buttons (guarded only by `type == :mock`); `check_staleness` handler ungated → `CaseClauseError` on free tier; apply/dismiss candidate handlers ungated; no data-layer gate on `TestUpdateCandidate`. | HIGH |
| 3 | `rate_limiting` | MCP `update_tenant_rate_limits` ungated; `PATCH /api/system/tenants/:id` uses `authorize?: false` and accepted rate-limit fields — reachable by any User API key. | HIGH |
| 4 | `compiled_rules` (now `compiled_pipelines` and `compiled_tests`) | MCP `compile_rules` / `set_active_rule_version` / `deactivate_rules` ungated; `CompilationSupervisor.compile_tenant` choke point had no check. | MEDIUM |
| 5 | `compiled_proxy_users` | LiveView `update_user_version` handler ungated (the version-pin MCP tools don't expose those fields, so no MCP vector). | MEDIUM |
| 6 | `protocol_bridging` | MCP `update_tenant_protocol`, `PATCH /api/system/tenants/:id`, and Ash `:update_protocol` all accepted the policy field with no license check. | LOW (only lets a free user *restrict* their own bridging) |

### Fixes applied (2026-07-23)

Every leak is now closed with defense in depth — a data-layer/action-layer gate
plus a UI/handler gate. Regression tests live in
`test/alternera_proxy/licensing_enforcement_test.exs` (each flips one feature off
and asserts the enforcing path denies the operation, with a positive control).

**Design rule: reverting to the free-tier default is always allowed.** Every
gate only blocks moves *away from* the free-tier default. Moves *back to* it —
`rate_limit_enabled: false`, `protocol_bridging: :any`, clearing a proxy-user
version pin (nil), removing a tenant member, deactivating compiled pipelines /
`activate_compiled_pipelines(null)`, disabling compiled tests — stay open with the
feature off, so a downgraded install is never locked into licensed settings it
can no longer change. "Free-tier default" = the Ash attribute default (every
install starts there); the comparison lives in
`AlterneraProxy.Licensing.sets_non_default?/3`.

**New reusable building blocks**
- `AlterneraProxy.Policies.ChangingAnyAttribute` — a policy condition that is true
  when a changeset changes **any** of a set of attributes *to a non-default
  value*. Needed because the built-in `changing_attributes/1` is **AND**
  semantics (true only when *all* listed attributes change), which is wrong for
  field-level license gating; the default-awareness implements the revert rule
  above. Atomic-update aware: on Ash 3 atomic updates the new value lives in
  `changeset.atomics` (as a cast literal), not `changeset.attributes` — a
  non-literal expression atomic can't be compared statically and conservatively
  counts as non-default. Used for the rate-limit, protocol-bridging, and
  proxy-user-version field gates.
- `AlterneraProxy.Licensing.sets_non_default?/3` — true when a value differs from
  the attribute's declared default; shared by the Ash check and the two
  `authorize?: false` source-level gates.

**Data-layer (Ash policy) gates** — cover UI, MCP, and JSON:API paths that
authorize normally (all field-level gates apply only to non-default values, per
the revert rule above):
- `UserTenantMembership` create/update → `forbid_unless :multi_tenant`.
  `:destroy` is deliberately ungated (removal moves back toward single-user).
- `Tenant` `:update`/`:update_rate_limits` when a rate-limit field changes →
  `forbid_unless :rate_limiting`.
- `Tenant` `:update`/`:update_protocol` when `protocol_bridging`/
  `allowed_protocol_bridges` changes → `forbid_unless :protocol_bridging`.
- `ProxyUser` create/update when a version-pin field changes →
  `forbid_unless :compiled_proxy_users`.
- `TestUpdateCandidate` all actions → `forbid_unless :test_staleness`
  (`policy always()`). On reads this manifests as an empty result set (Ash
  filters unauthorized reads), which is still "blocked".

**Source-level gates** — for the two paths that use `authorize?: false` and so
skip Ash policies (both only gate non-default values, per the revert rule):
- `SystemController.update_tenant` (`PATCH /api/system/tenants/:id`) strips
  rate-limit and protocol-bridging fields set to non-default values when the
  feature is off (`strip_licensed_fields/1`). The streaming-bridge fields stay
  free.
- MCP `SettingsTools.do_update` rejects `update_tenant_rate_limits` (when a
  field is set to a non-default value) and strips non-default bridging fields
  on `update_tenant_protocol` when disabled.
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
- The proxy-user `update_user_version` handler gates on `:compiled_proxy_users`
  only when pinning a version (clearing the pin stays open).
- `tests_live.ex` `toggle_compiled_enabled` gates only the enabling direction;
  `users_tab.ex` `delete_member` is ungated (matches the destroy policy).

### Two systemic root causes

Most leaks trace to two shared patterns, not twelve independent bugs:

1. **`SystemController.update_tenant` does `Tenant.update(..., authorize?: false)`**
   (`controllers/system_controller.ex`) with a broad field allowlist
   → it bypasses *every* Ash policy for `rate_limiting` and
   `protocol_bridging`, and is reachable by any tenant API key on the `:tenant_api`
   pipeline. Adding data-layer policies will **not** protect this path; it must
   strip gated fields explicitly on free tier (or stop bypassing authorization).
2. **`admin_tools.ex extract_context/1` passes `authorize?: false`**
   (`mcp/admin_tools.ex`) → all MCP membership tools skip data-layer policies
   entirely. This is what makes `multi_tenant` fully open over MCP.

Plus a structural gap (**since addressed** — see "Fixes applied" above): the audit
found **no `FeatureEnabled` policy on `Tenant`, `UserTenantMembership`, `ProxyUser`,
or `TestUpdateCandidate`** — those features were enforced only in LiveView/UI
handlers, which MCP and controllers bypass. The fix replicated the data-layer Ash
policy pattern already used by the two airtight features (`multi_user`,
`variables`), and added explicit source-level strips/guards for the two
`authorize?: false` paths (`SystemController.update_tenant` and the MCP membership
tools) that Ash policies cannot cover.

## Sharp edges worth knowing

1. **`rate_limiting` enforcement ignores the license.** The checker reads only the
   tenant DB flag, so a tenant enabled while licensed (or via super-admin / system
   actor) is still rate-limited on free tier despite the hidden config card.
   Mitigated by the revert rule: setting `rate_limit_enabled: false` (and
   nil-ing thresholds) stays allowed on free tier through every surface.
2. **`compiled_proxy_users` is effectively redundant.** It hides dropdowns that can
   only be populated by `compiled_pipelines` or `compiled_tests`; with no compiled versions there is
   nothing to pin.
3. **`:features` config key is shared** by both `AlterneraProxy.Licensing` overrides
   and the unrelated `AlterneraProxy.Features` toggle module — a namespace collision
   to be aware of when editing that config.
4. **`multi_user` enforcement depends on default domain authorization.** If anyone
   adds `authorize?: false` to the MCP `create_user` tool (as the membership tools
   already do), `multi_user` leaks instantly. Worth a regression test.
