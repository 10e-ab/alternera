# Renaming ReactiveProxy to Alternera

**Status:** carried out on 2026-10-28 by
[10e-ab/reactive_proxy#494](https://github.com/10e-ab/reactive_proxy/pull/494),
following "Order of work" below; the text after this line describes the
tree as it was before. Nothing is kept for the old name, because the
product has not been released: there is no env-var fallback (item 1 of
"Needs a compatibility step" was dropped), and the `reactive-proxy-*`
headers of item 4 were renamed to `alternera-proxy-*` like everything
else, with no old name accepted.

The plan did not list the `reactive_*` UI component library
(`<.reactive_button>`, `ReactiveCoreComponents`, `reactive_*.ex`). A
second script, `scripts/rename_reactive_components.sh`, renames it to
`alternera_*` (`<.alternera_button>`, `AlterneraCoreComponents`); a
branch cut before both renames runs the two scripts in that order in the
step 5 rebase:
`git rebase --exec 'scripts/rename_to_alternera.sh && scripts/rename_reactive_components.sh && git commit -a --amend --no-edit' <pre-rename-main>`.

Everything known about the rename as of 2026-10-28, measured on `main` at
`cdadc5ae8`. Written so that the whole file can be pasted as the first
message of a fresh session: it holds the decision, the inventory, the
order of work, the data-compatibility items and the operator checklist.
Nothing in the code has been renamed yet.

## The decision

On 2026-10-24 the product name became **Alternera** (Swedish *alternera*,
"to alternate": the rule engine decides per request between passthrough
and record, upstream and mock, rewrite and not). The planned family is
Alternera Proxy and, later, Alternera Integration. Research at decision
time found no ALTERNERA trademark in the WIPO Global Brand Database, the
`alternera` names free on Hex and npm, and alternera.io/.dev/.app/.se/.eu
unregistered (alternera.com is parked). One known risk: in Spain
"-era" plus *alternar* can read as *chica de alterne*; the advice was to
ask a few Spanish speakers before printing anything. Rejected candidates
(Capera, Arkera, Mera, Live Proxy, Traxy, Roxy) need not be re-proposed.

### The code prefix: decided 2026-10-28, option A

| Form today | Option A (chosen): one-to-one | Option B: rejected |
|---|---|---|
| `ReactiveProxy`, `ReactiveProxyWeb` | `AlterneraProxy`, `AlterneraProxyWeb` | `Alternera`, `AlterneraWeb` |
| `:reactive_proxy` (OTP app, config key) | `:alternera_proxy` | `:alternera` |
| `reactive_proxy` (paths, DB, release, images) | `alternera_proxy` | `alternera` |
| `reactive-proxy` (headers, logo, compose project) | `alternera-proxy` | `alternera` |
| `REACTIVE_PROXY_*` (env vars) | `ALTERNERA_PROXY_*` | `ALTERNERA_*` |
| `Reactive Proxy` (user-visible copy) | `Alternera Proxy` | `Alternera` |

Option A was chosen. It is a pure substitution with no judgment calls,
so a script can do it and re-do it on any branch that is in flight; the
product is called "Alternera Proxy", so the module prefix says what the
code is; and it leaves the bare `Alternera` namespace free for the shared
kernel or the integration product later, when the modular work in
`MODULARIZATION_RESEARCH.md` gets that far. Option B would have read
better in module names but mixed a naming redesign into a rename.
Everything below assumes A.

Also in scope, decided 2026-10-28: every abbreviation of the old name
goes too, so nothing in the tree still spells "reactive proxy" in any
form.

| Form today | Becomes | Where |
|---|---|---|
| `rp-` CSS class prefix (127 classes) | `ap-` | 2,096 uses in `lib`, 194 in `assets/css`, 18 in `assets/js`, 102 in `test`, 14 in `system_test`, 10 in `docs` |
| `--rp-` CSS custom properties (6) | `--ap-` | `assets/css` |
| `rp_` container and service names (`rp_demo_app`, `rp_db`, `rp_endpoint`, `rp_ha_rp1`, `rp_ha_rp2`, `rp_ha_lb`) | `ap_` | compose files, `deploy/ha-example`, scripts, docs |
| `RP_P12_*` (four test-script variables) | `AP_P12_*` | two scripts |
| Erlang cookie `reactive_proxy_secret`, node `reactive_proxy@…` | `alternera_proxy_secret`, `alternera_proxy@…` | covered by the `reactive_proxy` substitution: `CLAUDE.md`, `env.test.example`, `load_test/*`, `system_test/*`, three docs |

The only exclusion left is the repository folder on disk (see "Things
that should not be renamed" below).

## Footprint

Counted with `grep -rI`, excluding `deps`, `_build`, `node_modules`,
`.git` and `.claude`:

| Form | Occurrences | Files |
|---|---|---|
| `ReactiveProxy` (covers `ReactiveProxyWeb`) | 22,280 | 3,982 |
| `reactive_proxy` | 3,011 | 602 |
| `reactive-proxy` | 431 | 93 |
| `REACTIVE_PROXY` | 217 | 47 |
| `Reactive Proxy` | 42 | 23 |
| `RP_` (four `RP_P12_*` test-script variables) | 10 | 2 |

By directory: `lib/reactive_proxy` 1,741 files, `lib/reactive_proxy_web`
907, `priv/repo` 365, `priv/resource_snapshots` 338, `test/support` 87,
`test/integration` 68, `test/unit` 58, `test/contract` 49, `test/live` 28,
`docs/internals` 20, `docs/user` 15, `assets/js` 13, and about 170 single
files across `system_test`, `load_test`, `conformance`, `scripts`,
`deploy`, `postman`, `config`, the Dockerfiles and compose files, `rel`,
`.github`, `README.md`, `CLAUDE.md`, `.sobelow-conf`, `.sobelow-baseline`
and the other `docs/*.md`.

Paths carrying the name (`git mv`):

- `lib/reactive_proxy.ex`, `lib/reactive_proxy_web.ex`, `lib/reactive_proxy/`, `lib/reactive_proxy_web/`
- `test/reactive_proxy/`, `test/reactive_proxy_web/`
- `lib/mix/tasks/reactive_proxy.reset_admin_password.ex` (the task name `mix reactive_proxy.reset_admin_password` changes with it)
- `postman/reactive_proxy_jsonapi_collection.json`, `postman/reactive_proxy_mcp_collection.json`
- `priv/static/images/reactive-proxy-logo.svg` and `.svg.gz`, plus two digested copies to delete and regenerate

## What the name is wired into

### Mechanical, covered by the substitution

- Module names, aliases, `use`/`import`, Boundary declarations in
  `lib/reactive_proxy.ex` and `lib/reactive_proxy_web.ex`.
- The OTP app: `app: :reactive_proxy` in `mix.exs`, 91 `config :reactive_proxy`
  blocks, 47 `otp_app: :reactive_proxy` (Ash domains, repos, endpoint,
  Oban, gettext, Cloak vault), 636 `Application.get_env(:reactive_proxy, …)`
  calls. The esbuild and tailwind profiles in `config/config.exs` are
  named `reactive_proxy:`; `assets/js/app.js` imports
  `phoenix-colocated/reactive_proxy`, a path LiveView derives from the
  app name, so it must change with it.
- `priv/repo/migrations` (364 files name `ReactiveProxy.Repo.Migrations.*`;
  the `schema_migrations` table stores version numbers only, so renaming
  the modules is safe) and `priv/resource_snapshots` (338 files name
  `ReactiveProxy.Repo`; renamed consistently, `mix ash.codegen --check`
  stays green). No table or column carries the app name.
- JS globals `window.ReactiveProxy` and `window.ReactiveProxyLuaEditor`,
  comments in `assets/js` naming web modules.
- The user guide (`docs/user`: `getting-started.md`,
  `connecting-clients.md`, `pipelines.md`, `admin-users-and-tenants.md`,
  `README.md`), the internals guide (19 chapters), 48 files under `docs/`,
  `README.md`, `CLAUDE.md`, `.github/copilot-instructions.md`, the two
  Postman collections, `deploy/ha-example/*`, `deploy/Caddyfile`.
- Visible copy, 20 string sites: the sign-in, setup and change-password
  pages, the `live_title` suffix in `layouts/root.html.heex`, the
  `aria-label` in `layouts.ex`, `auth_overrides.ex` (text and logo URL),
  `installation_settings.ex` and `system_settings.ex` defaults for the
  mail sender name, the test-email and invitation-email bodies,
  `licensing.ex`'s signing-key error text, the `Proxy-Authenticate` realm
  in `authenticator.ex`, the certificate organisation strings in
  `endpoint_certificate_provisioner.ex`, `tenant_ca_provisioner.ex` and
  `proxy_client_cert_generator.ex`, the `-n "ReactiveProxy-CA"` keychain
  command shown in `certificates_tab.html.heex`, and the Autobahn agent
  name in `conformance/autobahn_runner.ex`.

### Needs a compatibility step (the substantive work)

1. **Environment variables.** 47 distinct `REACTIVE_PROXY_*` names, all
   read in `config/runtime.exs` (63 reads) plus one in `config/dev.exs`.
   Operators' unit files and compose files set them. Add one helper in
   `runtime.exs` that reads `ALTERNERA_PROXY_X`, falls back to
   `REACTIVE_PROXY_X`, and logs one deprecation warning per old name found
   at boot. Remove the fallback after a release or two. `RP_P12_*` are
   test-script variables and just rename.
2. **Oban jobs.** 19 worker modules; `oban_jobs.worker` stores the module
   name as a string, so scheduled, retryable and snoozed jobs written
   before the deploy would fail with an unknown worker after it. Ship an
   Ecto migration (not an Ash one) that runs
   `UPDATE oban_jobs SET worker = replace(worker, 'ReactiveProxy.', 'AlterneraProxy.') WHERE worker LIKE 'ReactiveProxy.%'`.
   Cron entries re-register from `config/runtime.exs` on boot.
   `tests_list_tab.ex` queries by the worker string at two sites; the
   substitution covers them.
3. **Compiled pipeline and test modules.** `Pipelines.Compiler` stores
   generated modules in the database (`compiled_modules`: `module_name`
   such as `ReactiveProxy.CompiledPipelines.Tenant…_v…`, `beam_bytecode`,
   `source_code`), and `Pipelines.Runtime` loads them with
   `:code.load_binary/3`; `Testing.TestsCompiler` does the same for
   tests. The stored bytecode calls `ReactiveProxy.*` runtime modules that
   will not exist after the rename, so every stored module is stale the
   moment the new release boots. Read `compilation_status.ex`,
   `compilation_supervisor.ex` and `compiled_version_pruner.ex` to pick
   the mechanism: either a migration that clears the compiled rows so the
   supervisor recompiles each tenant on boot, or a version bump that
   makes every stored module out of date. Verify with
   `test/reactive_proxy/pipelines` and the compiled-mode system tests.
4. **Wire-level header names.** 25 distinct `reactive-proxy-*` HTTP
   header names are part of the proxy's client-facing protocol:
   `reactive-proxy-test-id`, `-type`, `-result`, `-executed`, `-seq`,
   `-report`, `-create`, `-update`, `-delete`, `-labels`, `-delay`,
   `-error`, `-mock-url`, `-spy-url`, `-spy-seq`, `-failure-reason`,
   `-assert-request-body`, `-assert-request-body-skip`,
   `-count-exclude-path`, `-create-exclude-url`, `-create-include-url`,
   `-create-max-depth`, plus `reactive-proxy-pipelines-handler`,
   `reactive-proxy-leaf-mint` and the MCP client name
   `reactive-proxy-assistant`. They are written in `spy_injection.ex`,
   `recording.ex`, `test_id_header.ex` and friends, read by the system
   tests (`system_test/`, 143 mentions) and documented in
   `docs/user/connecting-clients.md`. Decide once: either keep these
   names unchanged (they are a protocol, like `x-forwarded-for`, and
   nothing forces a product name into them) or emit the new names and
   accept both on input for a release. Keeping them is the smaller
   change and the safer one for existing clients.
5. **MCP tool-name prefix.** `lib/reactive_proxy/assistant` matches tool
   names literally as `mcp__reactive_proxy__…` (five sites). The prefix
   comes from the server name the in-app MCP client registers, also in
   this repository, so the substitution keeps them consistent. External
   users who configured the server under the name `reactive_proxy` in
   their own MCP clients are unaffected; the server name is theirs.
6. **Session cookie.** `_reactive_proxy_key` (`endpoint.ex`, per-port
   variants in `config/dev.exs`). Renaming it signs every browser out once
   after the deploy. Acceptable; say so in the release note.
7. **Log file.** `logs/reactive_proxy.log` becomes
   `logs/alternera_proxy.log` (`config/config.exs`, `config/runtime.exs`,
   `application.ex`, `file_log_format.ex`). Log shippers that tail the
   old path need the new one.
8. **Release and container names.** The release is `_build/<env>/rel/reactive_proxy`,
   copied in `Dockerfile:237`; `rel/overlays/bin/{server,migrate,seed}`
   and the `.bat` twins exec `./reactive_proxy`; `docker-compose.prod.yml`
   runs `/app/bin/reactive_proxy start`, names the image
   `reactive_proxy:prod` and the containers `reactive_proxy_prod_*`;
   `docker-compose.yml` names `reactive_proxy_postgres`,
   `reactive_proxy_app`; `deploy/ha-example` uses `reactive_proxy:ha-example`
   and the compose project `reactive-proxy-ha-example`. All substitution,
   but each is an operator-visible path or name: list them in the release
   note.
9. **Database names.** Defaults `reactive_proxy_dev` (`config/dev.exs`,
   four repos, overridable with `DB_NAME`), `reactive_proxy_test` plus
   `MIX_TEST_PARTITION` suffixes, `POSTGRES_DB` in compose. Changing the
   defaults makes every developer's existing database invisible until
   they either set `DB_NAME` or run
   `ALTER DATABASE reactive_proxy_dev RENAME TO alternera_proxy_dev;`
   (same for the test databases). Put that line in the PR description.
   Docker volumes and the default network are named after the compose
   project, which is the folder name unless `name:` is set; the
   `ha-example` relies on the external network `reactive_proxy_default`.
10. **Erlang node name and cookie.** `reactive_proxy@127.0.0.1` with
    cookie `reactive_proxy_secret` appears in `CLAUDE.md`,
    `env.test.example`, `scripts/livebook.sh`, the load-test and
    system-test scripts and scenarios, `tenant_ca_backfill.ex` and
    `proxy_helpers.ex` doc examples, three docs, and as a placeholder in
    the Observatory target form. The substitution renames all of it to
    `alternera_proxy@…` and `alternera_proxy_secret`. A node and the
    tools that connect to it must agree, so every place a node is
    started with the old name or cookie (the dev box deploy user's
    `~/.bashrc`, the Mac Mini playground, the `rp_demo_app` Docker demo,
    anyone's local `iex --name … --cookie …` habit) changes in the same
    step, and a node already running keeps the old values until it is
    restarted. The Observatory stores the operator's node name per
    target in the database; those rows are the operator's and are
    updated by hand when the node is restarted under the new name.
11. **Certificates already issued.** New tenant CAs, endpoint
    certificates and client certificates will carry `O=AlterneraProxy`;
    ones already issued keep `O=ReactiveProxy` and keep working. Nothing
    to migrate; the conformance fixtures regenerate.
12. **Sobelow baseline.** `.sobelow-baseline` holds 310 lines with module
    or path names; regenerate it after the rename rather than editing it.

### Things that should not be renamed, or not in this PR

- **The repository folder on disk.** Claude Code's project memory is
  keyed by the folder path (`~/.claude/projects/-Users-johan-projects-10e-reactive-proxy`),
  every worktree lives under `.claude/worktrees/` inside it, and
  compose derives volume and network names from it. Rename the GitHub
  repository (GitHub redirects the old URL; `git remote set-url` on each
  clone) but keep the local folder, or move the memory directory with it.
- **The GitHub repository name** can be renamed independently; the CI
  image is `ghcr.io/${{ github.repository }}/ci:latest`, so the rename
  changes the image path and the first run after it rebuilds the image
  (`ci-image.yml`).
- **Table and column names**: none carry the app name. Leave the schema
  alone.

## Order of work

The rename conflicts with every open branch, so it goes in a quiet
window: no open PRs (there were none on 2026-10-28), and worktrees with
uncommitted work parked. Everything lands as **one PR with one code
commit** plus one for the compatibility pieces, so a reviewer sees the
mechanical part separately from the judgment calls.

1. **Write the script first**, `scripts/rename_to_alternera.sh`, and
   commit it. It does the `git mv` of the paths above, then the
   substitutions over tracked text files in this order, longest form
   first so a shorter form never splits a longer one:
   `ReactiveProxy` → `AlterneraProxy`, `REACTIVE_PROXY` → `ALTERNERA_PROXY`,
   `reactive_proxy` → `alternera_proxy`, `reactive-proxy` → `alternera-proxy`,
   `Reactive Proxy` → `Alternera Proxy`, `RP_P12_` → `AP_P12_`, then the
   abbreviations with a boundary so they never match inside another
   word: `--rp-` → `--ap-`, and `rp-` → `ap-` only where the preceding
   character is not a letter, digit, underscore or hyphen (in sed terms
   `s/\([^A-Za-z0-9_-]\)rp-/\1ap-/g` plus the line-start case), and
   `rp_` → `ap_` the same way, limited to the compose files, `deploy`,
   `scripts` and docs (the `rp_enabled` and `rp_max` variables in `lib`
   are not the prefix and stay). A check that no letter-preceded `rp-`
   exists today found none, so the boundary rule is safe. Use
   `git ls-files -z | xargs -0 grep -Il` to pick files, never `-r` over
   the tree, so `deps`, `_build`, `node_modules` and the untracked
   `.specify` stay untouched. The script is idempotent. It stays in the
   repository for a few weeks because it is also how a stale branch is
   brought across (below), then it is deleted. After the class rename,
   `grep -rn 'rp-' assets/css lib test` must be empty, and the browser
   check in step 4 covers the styling since Tailwind's components layer
   in `assets/css/app.css` is where the classes are defined.
2. **Run it, then rebuild what is generated:** `mix format` (whole tree),
   `mix compile --warnings-as-errors`, `mix ash.codegen --check`,
   `mix assets.build` and `mix phx.digest` for the renamed logo (delete
   the two old digested copies), the user-guide build, `mix sobelow`
   baseline regeneration, and `git grep -i reactive` until the only hits
   are the deliberate compatibility fallbacks and history notes.
3. **Add the compatibility pieces** as the second commit: the env-var
   fallback helper, the Oban worker migration, the compiled-module
   invalidation, the header decision (keep or dual-accept), the release
   note text listing items 6 to 10 above with the `ALTER DATABASE` line.
4. **Verify:** `mix precommit`, the full `mix test` (CI runs it; locally
   `scripts/run_parallel_tests.sh`), boot the dev server with the renamed
   database and sign in, run `system_test/proxy_flow_test.exs` and
   `system_test/testing_response_headers_test.exs` against it, run
   `test/reactive_proxy_web/user_docs_app_links_test.exs` and
   `mix docs.verify_report`, render the internals guide
   (`ASDF_RUBY_VERSION=3.4.3 asciidoctor -o /dev/null --failure-level=WARN docs/internals/index.adoc`),
   and check the MCP server answers a `tools/list` under the new prefix.
5. **Merge, then bring across anything that was in flight.** For a branch
   cut before the rename: rebase it onto the last pre-rename commit of
   `main`, rewrite each of its commits with the script
   (`git rebase --exec 'scripts/rename_to_alternera.sh && git commit -a --amend --no-edit' <pre-rename-main>`),
   then rebase onto the post-rename `main`. Both sides then made the same
   textual change and the rebase is clean. Never merge `main` into a
   branch.
6. **Operators** (also the dev box, the Mac Mini playground and the
   `rp_demo_app` Docker demo on port 4100): set the new env vars or rely
   on the fallback for now, rename or re-point the database, update unit
   files for the new release binary path, expect one forced sign-out, and
   change the log path in any shipper. `git remote set-url` after the
   GitHub rename.

## Size

One working day for one person or one session: the substitution and
moves are an hour including the rebuilds; the compatibility pieces and
their tests are the rest; CI is about 15 minutes per run. The risk is
not in the volume but in items 2, 3 and 4 of the compatibility list, and
each of those has a test that proves it.

## Why first, before the remaining modular work

The remaining steps in `MODULARIZATION_RESEARCH.md` (five Boundary
namespaces with explicit exports, the proxy interception hook, the plugin
SDK) all create new module names. Named before the rename they are
renamed twice; named after it they are born right. The compile
decoupling and the editor split are done, so nothing large is in flight,
which is the window this needs.

## Release note

What an operator or developer sees change when the rename lands. Every
item below is also in the pull request that carried it out.

- **Environment variables** are `ALTERNERA_PROXY_*` now, and the old
  `REACTIVE_PROXY_*` names are not read at all: no fallback and no
  warning. Rename them in every unit file, compose file and shell profile
  before the deploy, or the node runs on the defaults. `RP_P12_*` in the
  test scripts are `AP_P12_*`.
- **Release and binary**: the release is `_build/prod/rel/alternera_proxy`
  and the binary `bin/alternera_proxy` (`bin/server`, `bin/migrate` and
  `bin/seed` call it); unit files that exec `bin/reactive_proxy` need the
  new path. The admin-password task is
  `mix alternera_proxy.reset_admin_password`.
- **Docker**: the production image is `alternera_proxy:prod` with
  containers `alternera_proxy_prod_*`; the dev compose file names
  `alternera_proxy_postgres` and `alternera_proxy_app`; the HA example
  builds `alternera_proxy:ha-example` under the compose project
  `alternera-proxy-ha-example`, with containers `ap_ha_rp1`, `ap_ha_rp2`,
  `ap_ha_lb` and the network `ap_db`. Compose volumes and the dev
  project's default network are named after the checkout folder, which
  did not move, so `reactive_proxy_default` and the existing volumes stay.
- **Databases**: the default names are `alternera_proxy_dev` and
  `alternera_proxy_test` (plus the `MIX_TEST_PARTITION` suffix), and the
  dev compose file creates `alternera_proxy_dev`. Keep an existing
  database by setting `DB_NAME`, or rename it:
  `ALTER DATABASE reactive_proxy_dev RENAME TO alternera_proxy_dev;`
  (the same for `reactive_proxy_test` and each partition database). A
  production `DATABASE_URL` is unaffected.
- **Sign-in**: the session cookie is `_alternera_proxy_key`, so every
  browser is signed out once after the deploy.
- **Log file**: `logs/reactive_proxy.log` is `logs/alternera_proxy.log`;
  a log shipper tailing the old path needs the new one.
- **Erlang node and cookie**: `alternera_proxy@127.0.0.1` with cookie
  `alternera_proxy_secret` in the scripts and docs. Anything that starts a
  node or connects to one (the dev box's `~/.bashrc`, the Mac Mini
  playground, the Docker demo, Observatory targets that store a node
  name) changes together, and a running node keeps its old name until it
  restarts.
- **Compiled pipelines, mocks and spies**: every stored module was built
  under the old module names, so it no longer loads. Each tenant in
  compiled mode evaluates interpreted (the same answers, slower) and its
  compilation status says it needs a recompile until someone recompiles;
  a proxy user pinned to an old version is interpreted until re-pinned to
  a recompiled one. The matching-semantics version went from 12 to 13 to
  say so.
- **Oban jobs** written before the deploy are rewritten to the new worker
  names by the `rename_to_alternera` migration, in every state.
- **Mail**: the default sender name is "Alternera Proxy"; an installation
  still on the old default "Reactive Proxy" is switched by the same
  migration, and a name the operator chose stays.
- **Certificates**: new tenant CAs, endpoint and client certificates say
  `O=AlterneraProxy`; ones already issued keep `O=ReactiveProxy` and keep
  working. The endpoint certificate downloads as
  `alternera-proxy-endpoint.pem`, and the macOS keychain command shown on
  the Certificates tab names the CA `AlterneraProxy-CA`.
- **HTTP headers**: the proxy's request and response headers are
  `alternera-proxy-*` now (`ALTERNERA-PROXY-TEST-ID`,
  `ALTERNERA-PROXY-TEST-CREATE`, `ALTERNERA-PROXY-SCENARIO-EXECUTION-ID`,
  `x-alternera-proxy-depth`, …), and the old `reactive-proxy-*` names are
  not recognised. A client or test suite that sends them needs the new
  names, and stored work that names an old header needs editing: a test
  whose conditions match on one (such as a mock that matches on
  `REACTIVE-PROXY-TEST-ID`), and a pipeline condition, step or Lua script
  that reads or writes one.
- **Assistant and MCP**: the in-app assistant's tool prefix is
  `mcp__alternera_proxy__`; an external MCP client keeps whatever server
  name it was configured with. The Postman collections are
  `postman/alternera_proxy_*_collection.json`. An unsent assistant draft
  kept in the browser from before the deploy is not restored.
- **CSS**: the `rp-` component classes and `--rp-` custom properties are
  `ap-` and `--ap-`; only matters to someone styling the UI from outside.
