# Dropping "Proxy": Alternera Proxy → Alternera

**Status:** option B carried out on 2026-11-25 on branch
`claude/rename-drop-proxy` with `scripts/rename_drop_proxy.sh`. The text
below is the analysis as written before the rename, measured on `main` at
`7b6e6f0c4`; "Carried out" at the end records how each judgment call was
settled.

## The question

The product is "Alternera Proxy". It now also does pipelines, queue
consuming, schedules, a schema registry, API definitions with releases,
drift and served docs, Camel and WebAssembly steps, resource packages and a
CLI. "Proxy" names one component, not the product. Should the product
become "Alternera", and should the code follow?

The October decision (`RENAME_TO_ALTERNERA.md`, option A) kept
`AlterneraProxy` on purpose: the plan was a family of "Alternera Proxy"
and, later, "Alternera Integration", with the bare `Alternera` namespace
held back for a shared kernel. A single product called "Alternera"
reverses that plan, and that frees the bare namespace for the product
itself.

## Recommendation

1. **Rename the product to "Alternera"** in everything a user sees. This
   is about 25 string sites and needs no compatibility step.
2. **Rename the code too, now, in one PR** (option B below):
   `AlterneraProxy` → `Alternera`, `AlterneraProxyWeb` → `AlterneraWeb`,
   `:alternera_proxy` → `:alternera`. The deciding reason is the plugin
   SDK: `AlterneraProxy.Plugin.*` is the contract that 101 `use` sites
   and `docs/WRITING_PLUGINS.md` teach. Before release it can change
   with no compatibility layer. Once a third party has
   written a plugin, a rename breaks their code.
3. **Keep "proxy" wherever it names the component**: forward proxy,
   reverse proxy, proxy port, proxy users, `Alternera.Proxy.*` (which
   stops stuttering: `AlterneraProxy.Proxy.HttpProxyServer` becomes
   `Alternera.Proxy.HttpProxyServer`), and `ALTERNERA_PROXY_PORT`.

Budget about one working day plus a CI round, as in October. The risk is
in five judgment calls, listed under "Not mechanical". The volume itself
is not the risk.

## Why the code is already halfway there

The tree is already inconsistent, so leaving it is not neutral:

| Already says `alternera` | Still says `alternera_proxy` |
|---|---|
| CLI binary `alternera`, its env vars `ALTERNERA_URL`, `ALTERNERA_TOKEN`, `ALTERNERA_TENANT`, `ALTERNERA_CONFIG`, `ALTERNERA_PASSWORD` | Server env vars `ALTERNERA_PROXY_*` (55 names) |
| All 28 packages: `alternera_plugin_*`, `alternera_resource_*`, `alternera_ui_kit` | …whose modules are `AlterneraProxy.Plugin.*`, `AlterneraProxy.Resource.*` under `lib/alternera_proxy/` |
| Mix tasks `alternera.plugin_assets`, `alternera.resources.migrate` | Mix task `alternera_proxy.reset_admin_password` |
| `ALTERNERA_REVERSE_PROXY_ENABLED`, `ALTERNERA_WASM_*` | `ALTERNERA_PROXY_SHUTDOWN_DRAIN_SECONDS`, `ALTERNERA_PROXY_PRO`, … |
| CSS `alternera-*`, components `<.alternera_*>` | Headers `alternera-proxy-*` |
| GitHub repo `10e-ab/alternera_proxy` (already renamed) | Go module `github.com/10e-ab/alternera_proxy/cli` |

## Options

| | A: product name only | B: product + code (recommended) | C: product + code, keep the wire |
|---|---|---|---|
| UI, emails, docs, assistant prompt | Alternera | Alternera | Alternera |
| Modules | `AlterneraProxy.*` | `Alternera.*`, `AlterneraWeb.*` | same as B |
| OTP app, DB, release, log, cookie | `alternera_proxy` | `alternera` | `alternera` |
| Env vars | `ALTERNERA_PROXY_*` | `ALTERNERA_*` (PORT keeps PROXY) | same as B |
| HTTP headers | `alternera-proxy-*` | `alternera-*` | `alternera-proxy-*` kept |
| Effort | 2 hours | ~1 day | ~1 day, minus the header work |
| Leaves behind | the inconsistency above, a public SDK named after the old product | nothing | product name on the wire forever |

C is the fallback if the header change looks too risky on the day: the
headers are a wire protocol like `x-forwarded-for`, nothing forces a
product name into them, and keeping them is the smaller change. I still
prefer B. Headers are what users type into their test clients, and
`docs/user/tests.md` and `connecting-clients.md` would otherwise teach
"Alternera Proxy" forever. CLAUDE.md already says a new header is
`Alternera-…`.

## Footprint

`git grep` over tracked files (6,312):

| Form | Occurrences | Files |
|---|---|---|
| `AlterneraProxy` (incl. `AlterneraProxyWeb`: 5,421) | 34,192 | 5,721 |
| `alternera_proxy` | 3,870 | 845 |
| `alternera-proxy` | 472 | 103 |
| `ALTERNERA_PROXY` | 247 | 51 |
| `Alternera Proxy` (prose) | 59 | 34 |
| `alterneraproxy` (Java package, Maven groupId) | ~30 | ~25 |

By top directory: `test` 2,322 files, `lib` 1,669, `priv` 908
(migrations + resource snapshots), `packages` 432, `system_test` 253,
`docs` 78, then `scripts`, `assets`, `load_test`, `conformance`, `cli`,
`rel`, `deploy`, `config`, compose and Dockerfiles.

Paths to `git mv`: `lib/alternera_proxy{,.ex,_web,_web.ex}`,
`test/alternera_proxy{,_web}`, `lib/alternera_proxy/` inside **every one
of 28 packages** (October had no packages), the mix task, the two Postman
collections, `priv/static/images/alternera-proxy-logo.svg{,.gz}`, and the
Java source tree `packages/alternera_plugin_camel/host_runtime/src/main/java/alterneraproxy/`.

That is about 50 % more than October's 22,280 occurrences, all of it the
same kind of text.

## Mechanical (the script covers it)

Copy `scripts/rename_to_alternera.sh` to `scripts/rename_drop_proxy.sh`,
with substitutions longest-first:

1. `AlterneraProxyWeb` → `AlterneraWeb`, then `AlterneraProxy` → `Alternera`
2. `ALTERNERA_PROXY_PORT` → protected (see below), then `ALTERNERA_PROXY_` → `ALTERNERA_`
3. `alternera_proxy` → `alternera` (OTP app, paths, DB names, cookie
   `_alternera_key`, log `alternera.log`, node `alternera@…`, cookie
   secret, `phoenix-colocated/alternera`, esbuild/tailwind profile names,
   `otp_app:`, every `config :alternera_proxy`)
4. `alternera-proxy-` → `alternera-` (headers, endpoint PEM filename,
   compose project, logo); `alternera-proxy` alone → `alternera`
5. `Alternera Proxy` → `Alternera`
6. `alterneraproxy` → `alternera` (Java package and groupId; October's
   script had no rule for this form, so it needs a new one)

Verification greps after the run: `git grep -iE 'alternera.?proxy'` should
hit only the protected names, this file, `RENAME_TO_ALTERNERA.md`, the two
scripts, and the two `rename_*` migrations.

Collision check, done: no `Alternera.*` module exists today, and no
`ALTERNERA_X` env var exists for any `ALTERNERA_PROXY_X`. Three kebab hits
(`alternera-assistant-…`, `alternera-test-…`, `alternera-test-flow-…`)
are prefixes of unrelated names (a header, test queue names, a CSS class)
and do not collide. The header one matters for a different reason,
covered under item 1 of the next section.

## Not mechanical (the judgment calls)

1. **The control-header prefix trap.** `TestHook` (`@control_prefix
   "alternera-proxy-"`), `TestFromExchange` (two sites),
   `ResponseDiffer` and `SimilarityMatcher` treat *every* header under
   the prefix as proxy-owned: it becomes an auto-label and a test
   condition. With the prefix shortened
   to `alternera-`, the existing `alternera-assistant-traffic` header,
   and every future `Alternera-…` header CLAUDE.md asks for, would join
   that family by accident. Fix: add `alternera-assistant-traffic` to the
   exclusions in `control_header_key?/1` and `creation_instruction_header?/1`
   (as #552 did for depth), add a test proving it is not a label, and add
   a line to CLAUDE.md's header rule saying a new `alternera-*` header is
   a control header unless excluded there. The H1 forbidden-trailer list
   in `H1Grammar` names the depth header literally, so the substitution
   covers it. Re-run `system_test/testing_response_headers_test.exs`.
2. **Env vars that name the component.** `ALTERNERA_PROXY_PORT` is the
   forward proxy's listen port (8888, `config/runtime.exs:484`); as
   `ALTERNERA_PORT` it would read as the web port. Keep it, protected in
   the script, beside the existing `ALTERNERA_REVERSE_PROXY_ENABLED`. The
   other 54 go to `ALTERNERA_*`. Every unit file, compose file, the dev
   box `~/.bashrc`, the Mac Mini playground and the Docker demo change in
   the same step. There is no fallback, the same as October.
3. **Release binary vs the CLI.** The release becomes `bin/alternera`,
   and the Go CLI is also called `alternera`. They are different programs
   with the same name, and the release's `start`/`remote`/`eval` subcommands
   look like CLI verbs. Recommend naming the release `alternera_server`
   in `mix.exs` `releases:` (`bin/alternera_server`, called by
   `bin/server`, `bin/migrate`, `bin/seed`, `Dockerfile`,
   `docker-compose.prod.yml`). One line in `mix.exs`, but it is a choice.
4. **The assistant's self-description.** `assistant/completion.ex` (three
   prompts) and `assistant/page_context.ex` tell the model it works in
   "Alternera Proxy, an HTTP proxy". The plain substitution leaves "an
   HTTP proxy", which undersells the product to the model as much as the
   name did to users. Rewrite those four sentences by hand (for example
   "Alternera, an API and integration platform with a forward and reverse
   proxy"), and re-run `mix assistant.eval` against the conventions set
   to check nothing regresses. This fix is worth doing even under option A.
5. **Wording in the user guide.** `getting-started.md` opens with
   "Alternera Proxy sits between your client and the services it talks
   to", and its sequence diagram names the participant "Alternera Proxy".
   After the substitution the sentence still describes only a proxy.
   Rewrite the opening paragraph by hand and bump `verified:` on every
   touched page (12 pages under `docs/user` mention the name).

## Data and operator compatibility

Same list as October, re-checked:

- **Oban jobs** store the worker module as a string. Add
  `priv/repo/migrations/<ts>_rename_drop_proxy.exs`, reusing
  `RenameToAlternera.rewrite/3` with
  `@old %{module: "AlterneraProxy", name: "Alternera Proxy"}`,
  `@new %{module: "Alternera", name: "Alternera"}`. It also switches the
  default mail sender name where the operator kept the default. Careful:
  the October migration file itself must keep its literal names, so
  exclude both migration files from the script, as October's script
  excluded its own.
- **Compiled pipelines and tests** are stored bytecode that calls
  `AlterneraProxy.*` (`Pipelines.Compiler`:
  `AlterneraProxy.CompiledPipelines.Tenant…`, `Testing.TestsCompiler`:
  `AlterneraProxy.CompiledTests`). Bump
  `Matching.semantics_version/0` from 14 to 15. Tenants run interpreted
  until recompiled, as in October.
- **Resource snapshots** in `alternera_resources_finance/priv` hold
  `"repo": "Elixir.AlterneraProxy.Resource.Repo"`. The substitution
  covers them. Then `mix ash.codegen --check` must stay green for both
  repos.
- **In-memory hashes** (`plugin_cache`, `runner/fill`, `script/memo`,
  `plugin_hosts` salt) hash terms that may hold module atoms, so caches
  miss once after the deploy. Harmless. The persistent store holds user
  values, not modules.
- **Session cookie** `_alternera_proxy_key` → `_alternera_key` (per-port
  dev variants too), so every browser is signed out once.
- **Databases**: `alternera_proxy_dev` / `_test` (+ partitions) →
  `alternera_dev` / `_test`. Put
  `ALTER DATABASE alternera_proxy_dev RENAME TO alternera_dev;` (and the
  test DBs) in the PR. Worktree servers that share the dev DB
  need it too, or `DB_NAME`.
- **Log file** `alternera_proxy.log` → `alternera.log`.
- **Node and cookie** `alternera_proxy@127.0.0.1` /
  `alternera_proxy_secret` → `alternera@…` / `alternera_secret`. Change
  CLAUDE.md, `env.test.example`, load/system-test scripts, and the
  Observatory targets stored in the DB, by hand.
- **Certificates**: new ones say `O=Alternera`, and the CA becomes
  `Alternera-CA`; issued ones keep working. The `Proxy-Authenticate`
  realm becomes `"Alternera"`, so clients with a cached realm prompt once.
- **MCP**: the in-app tool prefix becomes `mcp__alternera__` (ten literal
  sites; the substitution covers them), and the client name becomes
  `alternera-assistant`.
- **Go module path** `github.com/10e-ab/alternera_proxy/cli` follows the
  GitHub repository name, not the product. Leave it until the repository
  is renamed to `alternera`, then rename both together (GitHub redirects
  the old URL). The repository rename is a separate decision. Done after
  the rename merged: the repository is `10e-ab/alternera`, the module
  `github.com/10e-ab/alternera/cli`, and the links in
  `docs/WRITING_PLUGINS.md` and `TODO.md` follow it.
- **Camel host jar**: a Java package rename means `mvn package` and a new
  native-metadata recording (`record_native_metadata.sh`). Rebuild it with
  no Camel hosts running.
- **Camel routes and host projects outside the repository**: a route that
  names `alterneraproxy.pluginhost.SourceVerdictException` in an
  `onException` must name `alternera.pluginhost.SourceVerdictException`,
  or Camel cannot load the class and the route does not start; a host
  project's pom that depends on `alternera-camel-host` changes its
  `groupId` from `alterneraproxy` to `alternera`, or Maven cannot resolve
  the rebuilt jar. Both change together with the image the routes run on:
  a route naming the new class fails on a host built before the rename.
  The alternera-store demo has both (`camel/routes/bank.yaml`,
  `camel/host/pom.xml`), and beside them the old `config :alternera_proxy`
  key in `camel/plugins.exs` and the `ALTERNERA_PROXY_*` variables and
  database name in `compose.yaml`.
- **Docker**: `alternera_proxy:prod` / `:ha-example`, containers
  `alternera_proxy_prod_*` → `alternera*`. The `rp_demo_app` demo on
  :4100 must be rebuilt.
- **`.sobelow-baseline`**: regenerate it, do not edit it.
- **Not renamed**: the folder on disk (Claude memory is keyed by it), and
  table/column names (none carry the name).

## In-flight work

- 1 open PR (#838). Merge it first, or carry it across with the script
  rebase.
- 25 worktrees, 13 of them with uncommitted changes (including the
  uncommitted `camel-push-proxy` work and the main checkout's own four
  files). The October recipe works unchanged: rebase each branch onto the
  last pre-rename `main` with
  `git rebase --exec 'scripts/rename_drop_proxy.sh && git commit -a --amend --no-edit' <pre-rename-main>`,
  then onto the new `main`. Uncommitted work must be committed or stashed
  first. Choose a quiet window, or the rename becomes everyone's merge
  conflict.

## Order of work

1. Decide the five judgment calls above (and whether to rename the GitHub
   repo now).
2. Write `scripts/rename_drop_proxy.sh` with its test (mirroring
   `test/scripts/rename_to_alternera_test.exs`) and commit it.
3. Run it, then `mix format`, `mix compile --warnings-as-errors`,
   `mix ash.codegen --check`, `mix alternera.plugin_assets`,
   `mix assets.build`, `mix phx.digest`, each package's `mix test`
   (`cd packages/<name> && mix test`), the Go CLI tests,
   `mvn package` for the Camel host, and a Sobelow baseline regeneration.
4. Second commit: the judgment calls (header exclusion + test, release
   name, assistant prompts, guide prose, the migration, the semantics
   bump).
5. Verify: `mix precommit`, full suite in CI, sign in on a renamed dev DB,
   `system_test/proxy_flow_test.exs` and
   `testing_response_headers_test.exs`, the user-docs link and coverage
   tests, the asciidoctor render of both books, an MCP `tools/list`,
   and one Camel and one WASM step through a pipeline.
6. Release note: the October list with the new names, plus the release
   binary name and the header exclusion.

## Carried out

- **Script**: `scripts/rename_drop_proxy.sh` moved 3,998 paths and rewrote
  5,830 files. It leaves `ALTERNERA_PROXY_PORT`, the GitHub repository
  name `10e-ab/alternera_proxy` (links, the Go module path), the October
  rename's record (`RENAME_TO_ALTERNERA.md`, its two scripts and their
  tests, the `rename:keep` line in its migration) and this file alone.
- **Control headers**: `Alternera.Proxy.ControlHeaders` holds the prefix
  and the proxy's own headers under it (`@own`: depth, assistant traffic,
  release preview, caller, and the plugin hosts' call framing). `TestHook`,
  `TestFromExchange`, `ResponseDiffer` and `SimilarityMatcher` all ask it,
  so an own header behaves like any other header, as it did under the old
  prefix. CLAUDE.md says a new own header goes into that list.
- **Release**: `alternera_server` (`mix.exs` `releases:`), so
  `bin/alternera_server`; the CLI stays `alternera`.
- **Prose**: the assistant's three completion prompts, the getting-started
  opening and the internals overview call the product "an API and
  integration platform built around an HTTP proxy".
- **Data**: `20261125211705_rename_drop_proxy.exs` rewrites Oban workers
  (267,150 rows in the dev DB) and the default mail sender name;
  `Matching.semantics_version/0` is 15. A scan of the dev DB found no other
  stored module name or old header in pipeline or test definitions; the
  remaining hits are recorded traffic, metrics node names and assistant
  history, which stay as they were recorded.
- **Release node name**: `rel/env.sh.eex` names a clustered node after the
  release, so it is `alternera_server@<ip>`; every `bin/…` instruction (the
  sign-in page's lost-password hint, `Admin`, `Release`, the guide, the
  runbooks) says `bin/alternera_server`.
- **Local databases**: `config/dev.exs`, `config/test.exs` and
  `docker-compose.yml` read `alternera_dev` / `alternera_test`. A database
  made before keeps its old name, and Postgres's `POSTGRES_DB` only applies
  to a new volume, so each machine runs `scripts/rename_dev_databases.sh`
  once with its servers stopped (`PSQL="docker exec -i alternera_postgres
  psql"` for the compose database). There is no fallback to the old name:
  the product is unreleased and keeps no compatibility paths.
- **What users notice once**, deliberately without a shim, for the same
  reason:
  - the session cookie is `_alternera_key` (`_alternera_key_<port>` in
    dev), so every signed-in browser is signed out at the first request
    after the deploy;
  - the assistant's MCP server is `alternera`, so a conversation started
    before the deploy and resumed after it has `mcp__alternera_proxy__*`
    calls in its history; a call the agent repeats from there fails as an
    unknown tool, and the agent's next call uses the current
    `mcp__alternera__*` name from its tool list. A new conversation starts
    clean.
- **Not done here**: renaming the GitHub repository (and with it the Go
  module path), and the operator steps: env vars, the database rename
  above, node name and cookie on the dev box, the Mac Mini and the Docker
  demo, the Observatory targets' stored node names.
