# Sobelow Low-Threshold Triage

**Date**: 2026-08-10 (baseline extended 2026-08-11; second pass 2026-09-26;
third pass 2026-10-14; fourth pass 2026-10-18; fifth pass 2026-10-31; sixth
pass 2026-11-09; seventh pass 2026-12-04; eighth pass 2026-12-27)
**Scope**: all 196 findings from the weekly low-threshold audit
(`.github/workflows/sobelow-audit.yml`, scan of 2026-08-09, issue #62), then
the 113 call sites added by 2026-09-26 (issue #87), then the 40 added by
2026-10-14 (issue #203), then the 29 added by 2026-10-18 (issue #307)
**Outcome**: first pass 194 false positives and 2 genuine vulnerabilities;
second pass 111 false positives and 2 genuine vulnerabilities, all four
fixed — see "Genuine findings" and "Second pass (2026-09-26)". Third pass 40
false positives — see "Third pass (2026-10-14)". Fourth pass 29 false
positives, four of them removed from the code — see "Fourth pass
(2026-10-18)".

This supersedes the 2026-02-14 scan snapshot (since deleted), whose "likely
false positive" claims were never verified call-site by call-site.

## How the scans relate

| Scan | Threshold | Fails build on | Triaged findings filtered |
| --- | --- | --- | --- |
| Nightly CI on main (`elixir.yml`) | medium (`.sobelow-conf`) | high | no |
| Weekly audit (`sobelow-audit.yml`) | low | never (opens an issue) | yes, via `.sobelow-baseline` |

The weekly audit runs `scripts/sobelow_audit.exs`, which scans at low
threshold and lists only the findings beyond `.sobelow-baseline`, so the audit
issue means "something new appeared". The baseline keys a finding on check,
file and variable, one line per finding, and compares counts: a triaged call
site that moves is still accepted, a new call site of the same check on the
same variable in the same file is one more than the baseline allows and is
listed.

A scan stops at its root's `lib`, so both scans run again with `--root` for
each folder under `packages/`.

The `File.read!` in `Alternera.Plugin` is accepted: it runs at compile
time, on the path a plugin's author writes in `docs:`, so no request reaches
it.

Sobelow's own skip fingerprints (`--mark-skip-all` into `.sobelow-skips`, the
first pass's mechanism) hash the line number. Any edit above a triaged call
site made it new again, and by 2026-09-26 the audit was re-posting 216
findings, 103 of them triaged ones that had only moved. Regenerate the baseline
only after triaging what the diff lists:

```
elixir scripts/sobelow_audit.exs --update
```

A finding that is deliberate rather than mistaken, and would fail the PR
scan, carries a `# sobelow_skip ["Check.Name"]` comment above the function
clause. Both scans pass `--skip`, which honours it; the comment names the
clause, not a line, so it survives edits around it. There is one:
`InternalHttpClient.connect_opts/4`'s `verify: :verify_none` (sixth pass).

## Genuine findings (fixed)

### 1. Tenant-writable mock body path → arbitrary file read

`Testing.Test.request_body_file_path` / `response_body_file_path` are in the
resource's `accept` list (`@test_fields`), so they were settable through
JSON:API (`POST/PATCH /api/tenants/:tenant_id/tests`), MCP, and the test editor
form. Setting `response_body_file_path` also auto-stamps
`response_storage_type: :file`, and the readers used the value verbatim:

- `TestExecutor.retrieve_response_body/1` → `{:stream_file, path, size}` →
  `Proxy.Connect` (`File.open`) and `Streaming.H1PoolForwarder` (`File.read`),
  i.e. the mock streams the file to whoever triggers it through the proxy
- `ProbeExecutor.get_request_body/1` → `File.read`, then POSTed to the test's
  (also API-set) `target_url` — an exfiltration channel
- `ResponseDiffer.get_response_body/1` → rendered in the diff UI
- `ExportImport.Exporter.effective_body/2` → inlined into the tenant's YAML
  export. This one already read through `BodyStorage` (via `read_stored_body/2`),
  so it needed no call-site change — the `retrieve_body/1` guard below is what
  closes it. It is listed because it was an exfiltration path for the same
  tainted column, not because it was a separate unguarded sink.

Any authenticated tenant user could create a mock pointing at, say, another
tenant's decrypted CA key under `priv/ssl/tenants/...` and fetch it through the
proxy. Tenant scoping of the row gives no containment because the path is
absolute.

**Fix**: body file paths must resolve inside the configured body storage root.
- `BodyStorage.within_storage_root?/1` + `storage_root/0` (new)
- `BodyStorage.retrieve_body/1` refuses and logs otherwise
- `Testing.Test` rejects out-of-root paths at write time on create and update
- `TestExecutor` re-checks before streaming (rows predating the validation)
- `ProbeExecutor` and `ResponseDiffer` read through `BodyStorage` instead of
  calling `File.read/1` directly

The columns stay in `accept` because `AutoMockCreator` copies them off a
recorded exchange; containment is what makes that safe.

**Operational note.** Containment is evaluated against the *currently
configured* root, so changing `BODY_STORAGE_DIR` makes bodies stored under the
old root unreadable — they log `path_outside_storage_root` and serve empty
rather than reading through. Moving the storage root therefore means moving the
files with it. The fail-safe direction is deliberate, but it is a behaviour
change from "read whatever path the row holds". The same coupling is why a test
that swaps `:storage_paths` globally cannot be `async: true` (see
`test/alternera/proxy/body_tee_test.exs`).

### 2. MCP `save_to_file` → arbitrary file write

`Mcp.ProxyTools.get_http_exchange_body`'s `save_to_file` argument was passed
verbatim to `File.mkdir_p/1` + `File.write/2`. An MCP client could write
recorded body content (which it can also choose, by first sending a request
through the proxy) anywhere the node can write — API key files, seeds, config.

**Fix**: `save_to_file` is resolved with `Path.safe_relative/2` against a
dedicated export root (`:storage_paths, :mcp_export_dir`, default
`priv/mcp_exports`, `MCP_EXPORT_DIR` at runtime). Absolute paths and `..`
segments are rejected and logged.

## False positives by category

### Traversal.FileModule — 114 findings

The repo-wide pattern is *config root + internally generated segments +
literal or allowlisted basename*, so there is no attacker-supplied path
component to escape with.

- **`ssl/` (47)** — `certificate_manager.ex`, `certificate_helper.ex`,
  `leaf_certificate_minter.ex`, `certificate_bundle_builder.ex`. Paths are
  `ssl_base_dir` + `tenants/<uuid>/certificates/cert-<uuid>/` plus literal
  basenames (`ca.pem`, `leaf-key.pem`, …), or a per-operation temp dir
  (`System.tmp_dir!()` + `Ecto.UUID.generate()`, chmod 0700). The one place a
  hostname reaches a filename passes `valid_hostname?/1` (rejects `/ \ : ? " < > |`
  and `*`) and then `sanitize_filename/1` (replaces the same characters), so an
  SNI value of `../../etc/x` becomes `.._.._etc_x`. **Note**: `sanitize_filename/1`
  does not strip dots — containment rests entirely on the `/` and `\` replacement.
- **Recorders and body storage (about 30)** — `body_storage.ex`,
  `streaming_body_collector.ex`, `body_tee.ex`, `websocket_recorder.ex`,
  `http_exchange_recorder.ex`, `streaming/recording.ex`. `BodyStorage.generate_file_path/4`
  casts the tenant segment (`Ecto.UUID.cast/1`, falling back to `"system"`),
  sanitises the URL-derived segment (`~r/[^a-zA-Z0-9_-]/` → `_`, 50 chars), and
  takes the extension from a fixed content-type map.
- **Web reads (6)** — `http_tab.ex`, `search_live.ex`, `certificates_tab.ex`,
  `import_live.ex`. These read a path from an `http_exchanges` row (fetched
  tenant-scoped and policy-checked; the resource exposes no create/update route,
  so the column is not user-writable), a `Path.wildcard/1` result, or the
  LiveView-generated upload temp path — never a client-supplied name.
- **Destructive (`rm_rf`) calls** — `partition/file_cleanup.ex`,
  `certificate_manager.ex`, `body_storage.ex`, `temp_file_cleanup.ex`. Targets
  are built from `Partition.Naming` (compile-time table config + integer-formatted
  period), a DB uuid, or `Path.wildcard` over `proxy_body_*.tmp` in tmp_dir.
- **Observatory, reverse proxy, testing helpers** — manifest/report paths come
  from `File.ls/1` filtered by strict filename regexes, or are literals joined to
  a config root.

### SQL.Query — 34 findings

Postgres cannot parameterise identifiers, so partition management interpolates
table names. In every case the interpolated value is a module attribute, a name
from `Partition.Naming` (built from the compile-time `@table_configs` map — an
unknown table type raises — plus an 8-hex short tenant id and a digits-only
period suffix), an integer, or a generated `$N` placeholder list. Every data
value is bound; `partition_maintenance_worker.ex` additionally
`Ecto.UUID.dump/1`s its ids, which raises on a non-UUID. The
LiveView findings (`observatory_live.ex`, `tenant_show_live.ex`,
`clients_tab.ex`) interpolate nothing user-supplied; browser params reach
these queries only as bound parameters or after allowlist validation.

`Manager.create_tenant_partition/2` splices a full `tenant_id` into
`FOR VALUES IN ('...')`, and `Naming.short_tenant_id/1` and
`Naming.storage_path/3` turn it into a table name and an `rm_rf` segment.
Every caller passes a DB-typed uuid; since 2026-09-26 all three also check it
themselves through `Naming.tenant_uuid!/1`, which raises on anything else.

### DOS.StringToAtom / DOS.BinToAtom — 47 findings

- **Test-only helpers (14)** — `start_test_instance/*` in `authenticator.ex`,
  `rate_limit_manager.ex`, `settings_cache.ex`, `certificate_manager.ex`,
  `routing_rule_engine.ex` (now `pipelines/engine.ex`), `stream_buffer.ex`. Guarded `when is_pid(test_pid)`,
  id is `:erlang.phash2/1`, clients exist only under `test/`.
- **Per-tenant stream atoms (13)** — `stream_types.ex`. Input is a tenant uuid
  normalised by `Ecto.UUID.cast!/1`; bounded by rows in `tenants`. Deleting a
  tenant does not reclaim its 12 atoms, so the bound is "tenants ever created
  since the last restart".
- **Web components (5)** — `accordion.ex`, `badge.ex`, `button.ex`,
  `indicator.ex`. The atoms come from module-attribute lists of literals; the
  caller-influenced `rest` map is only the target of `Map.drop`.
- **Config/telemetry key builders and enum lookups (the rest)** — keys are
  literals at the call site, `Map.fetch!` on a literal map (which raises on
  anything else), telemetry metadata from a fixed set, or values already
  validated against an allowlist (`validated_param/3` with `@valid_tabs`,
  `operator in ["equals", "starts_with"]`, the XML name regex plus a 128-char cap
  in `transformation.ex`).

Worth knowing, not a vulnerability: `rules_compiler.ex` (now
`pipelines/compiler.ex`) and `tests_compiler.ex` mint a module atom per
`(tenant, version)`. That grows with every pipeline/test recompile for the life
of the node and is never reclaimed. Purging superseded
`Alternera.CompiledPipelines.Tenant*_v*` modules after activation would
bound it.

### RCE.CodeModule — 1 finding

`release.ex:42` evaluates `priv/repo/seeds.exs` from the release's own `priv`
dir, invoked by an operator via `bin/alternera_server eval`. The path is
fixed and the file is baked into the image; anyone who can rewrite it already
has code execution.

## Follow-ups

Surfaced during the first pass. All but the last were closed on 2026-09-26:

- `search_live.ex` fell back to `SystemActor` when `current_tenant` is nil,
  which it can be (the default tenant failed to load, or no membership is
  left). It failed closed only because `HttpExchange` requires a tenant, so
  Ash refused the read. The fallback is gone: with no tenant the body lookup
  is refused and logged.
- `CertificateManager.build_tenant_cert_directory/2` interpolated `cert_id`
  without uuid validation. The first pass understated it: the certificates
  tab's `cert_id` comes from a browser event and also reaches
  `generate_domain_cert` and `delete_domain_cert`, and
  `get_certificate_for_domain_with_cert/3` joins it into the directory of the
  CA that signs. A `../<tenant>/certificates/cert-<id>` value made another
  tenant's CA sign a leaf for any hostname, filed where the client could list
  it, and let the client delete that tenant's leaves. The tab serves only the
  certificate, never its key, so no usable MITM credential left the node.
  `list_generated_domain_certificates/2`, `delete_domain_certificate/3` and
  `get_certificate_for_domain_with_cert/3` now refuse a tenant or certificate
  id that is not a UUID; another tenant's real certificate uuid only names a
  directory under the client's own tenant, which does not exist.
- `Partition.Naming.storage_path/3` (feeds `rm_rf`) validates its tenant
  segment through `Naming.tenant_uuid!/1`, as do `short_tenant_id/1` and
  `Manager.create_tenant_partition/2`. `BodyStorage.cleanup_tenant_files/1`
  and `TenantDeletion.purge_files/1` cast theirs.
- Still open: `within_storage_root?/1` compares expanded path strings, which normalises
  `..` but does not resolve symlinks. A symlink *inside* the storage root
  pointing outside it would pass containment and then be followed by
  `File.read`. Nothing plants such a link today — `generate_file_path/4` only
  writes real files, and its tenant and URL-derived segments are UUID-cast and
  regex-sanitised — so this is a defence-in-depth gap rather than a live hole.
  Closing it means resolving the real path (walking `File.lstat/1`, or a NIF)
  before the prefix check.

## Second pass (2026-09-26)

The 216 findings of the 2026-09-20 scan, matched against a scan of the
first-pass baseline commit on check, file and variable: 103 were first-pass
findings at new line numbers, 113 were new call sites. Each of the 113 was
traced to its origin.

### 3. Conformance case patterns → h2spec flags (fixed)

`run_conformance_tests` (MCP, `tenant_admin` or `developer`, Observatory
enabled) took `sections` and `exclude_cases` as free strings. They travel as
`CONFORMANCE_CASES` to the runner, which splits them on whitespace and commas,
and `H2specRunner.h2spec_args/3` appends the tokens to h2spec's argv. A token
starting with `-` became an h2spec flag: `-h`/`-p` pointed the run at any host
and port reachable from the node, with the result readable in the run's
output, and `-j` wrote the JUnit report over any file the node user can write.
It is argv, not a shell, so no command execution.

**Fix**: `Conformance.valid_case_pattern?/1` (one token, at most 128
characters, no whitespace, comma or control character, no leading `-`). The
MCP tool refuses a request carrying an invalid pattern, and
`TestWorker.conformance_env/1` drops and logs any that reach it by another
route. The other suites were not exposed: testssl allowlists its sections,
and Autobahn, the garden and the probe use the patterns as data, not argv.

### 4. Mock body path in another tenant's storage (fixed)

Finding 1's containment was root-wide, but every tenant's body files share
the root. A tenant that knew another tenant's body file path (a tenant uuid
plus a UUIDv7 exchange id or a random mock file name, which nothing shown to
another tenant reveals) could set it as a mock's `response_body_file_path`;
`Testing.Test` would copy it into the tenant's own mock storage, from where it
downloads, previews and serves.

**Fix**: `BodyStorage.within_tenant_storage?/2` accepts only
`{root}/tenants/{tenant}/` and `{root}/{tenant}/`. `Testing.Test` validates
both body path columns against it and adopts only files that pass, and
`TestBodyController` and the test editor preview check it before reading.
`TestExecutor` checks it against the tenant the mock is served for (the
compiled mock does not carry its own), both when streaming the body and when
reading it for the execution snapshot, which covers rows written before the
write-time check.

### False positives

- **Conformance runners, `MavenRunner`, `TestWorker` (60)** — report paths
  are `CONFORMANCE_REPORTS_DIR` (operator shell, never set by the worker) or
  `Download.reports_dir/1`, plus `"#{suite}_#{stamp}"` from fixed suite ids and
  a strftime stamp, plus literal file names. Report names read back come from
  `File.ls/1` filtered by `Conformance.report_file_regex/1`. The Maven
  protocol segment passes `Download.protocol?/1` (`http1`, `http2`). The
  per-case file names Autobahn's `index.json` lists are now followed only when
  they are bare file names.
- **SQL (7)** — the interpolated fragment is a module attribute or one of two
  literal aggregates (`COUNT(*)`, `MAX(requested_at)`); every value is bound.
- **Atoms (17)** — built from literal lists (`@latency_groups`,
  `@buffer_prefixes`, `@recording_buffers`, the RST_STREAM code names behind a
  range guard) or from client atoms that are all literals
  (`Pagination.assign_page/5`).
- **`ProcessTree` (4)** — `/proc/<int>/…` from an OS pid; `pgrep`/`ps` with
  argv built from literals and integers.
- **Storage, certificates, deletion (24)** — config roots plus UUID-cast
  tenant segments, generated mock file names, provisioner temp names
  (`<config path>.<unique integer>.tmp`), `SECURE_INGRESS_*` operator paths,
  the literal cgroup root, and the user guide builder, which runs at compile
  time over `docs/user/*.md`. The test body readers sit behind the containment
  checks above.

## Third pass (2026-10-14)

Issue #203 listed the 22 findings of the 2026-10-11 scan beyond the
baseline; by 2026-10-14 there were 40, all false positives. The 15
baseline entries the scan no longer reports were dropped with them: the
pre-D-15 PEM writes in `reverse_proxy/site_cache.ex`, the CA key writes
that moved from `certificate_manager.ex` into
`CertificateHelper.write_private_key_file!/2`, and the
`rules_compiler.ex` and `tests_compiler.ex` call sites that were renamed
or rewritten.

- **Atoms (12)** — `:"#{side}_…"` field names where `side` is `:request`
  or `:response`: a `when side in [:request, :response]` guard
  (`RecordedBody.read/2`) or literal call sites and
  `for side <- [:request, :response]` (`ExchangeSnapshot`,
  `ExchangeChanges`, `PipelineExecutionComponents`). `Matching.Heads`
  builds `:prefilter_equals` / `:prefilter_starts_with` from the literal
  ops `url_path_prefilter/3` returns. `PerformanceMetrics` takes `pct`
  from `@latency_groups`. `Pipelines.Compiler` is the renamed
  `rules_compiler.ex` (see "Worth knowing" above).
- **Body handles (7)** — `Plugin.Body` reads, links and removes the
  path of a `{:file, path, size}` handle. Only `BodyTee` and
  `Proxy.BodySpool` make one, from `BodyStorage.generate_file_path/4`; a
  handle is an Erlang tuple, which nothing decoded from a request, a row
  or JSON can produce.
- **Body storage writes and reads (7)** — `BodyTee`'s overflow file and
  `RewrittenBodies.store/4` come from `BodyStorage.generate_file_path/4`;
  `RewrittenBodies.read_entry/2` reads a row's path only after
  `BodyStorage.within_tenant_storage?/2`. `H2HolderCodec.mock_body_binary/1`
  reads the `{:stream_file, …}` path `TestExecutor` hands it, after the
  same check (finding 4).
- **Pipeline preview (6)** — `PreviewUpstream.body_file/2` is the body
  storage root plus the UUID-cast tenant and pipeline ids and a literal
  file name, never a path the saved entry names; the temp file is that
  path plus a unique integer.
- **Certificates and endpoint files (8)** — `write_private_key_file!/2`
  takes the CA key path built under `ssl_base_dir` from UUID-validated
  tenant and certificate ids; `prune_leaves/2` removes names it listed
  from that directory with `File.ls!/1`; the endpoint provisioner's paths
  are its storage directory plus module-attribute file names; `SiteCache`
  removes the literal `ssl_certs_dir/reverse` directory.

## Fourth pass (2026-10-18)

Issue #307 listed 24 findings of the 2026-10-18 scan beyond the baseline;
a scan of `main` the same day added 12 more from the assistant sidebar
(spec 057). The audit prints every call site of a check, file and
variable whose count grew, so 7 of the 36 lines were baselined sites
printed beside the new ones; 29 were new. All were false positives.

- **Removed from the code (4)** — `Pipelines.Flow` and
  `Pipelines.FlowCheck` turned the legacy keys (`on_receive`, `on_send`,
  `continue`, `on_error`) into atoms with `String.to_atom/1` to read a map
  that may carry either key form. The keys were always literals; a
  `@legacy_atoms` table now maps each to its atom, and `Map.fetch!/2`
  raises on anything else.
- **Partition SQL (5)** — new `partition_maintenance_worker.ex` call sites
  of the shapes the first pass covers: `default_table` from
  `Naming.default_partition/1`, and a staging table either named by
  `staging_table_name/1` (`@staging_prefix`, a table type from
  `@table_types`, a unique integer) or listed from `pg_class` and accepted
  only when `staging_table_type/1` matches `\A<type>_\d+\z` for a known
  type. Every data value is bound.
- **Atoms (4)** — `ExchangeChanges` and `RewrittenBodyComponents` build
  `:"#{side}_…"` field names; every caller passes the literal `:request`
  or `:response` (`for side <- [:request, :response]`, the component's
  `values: [:request, :response]` attr). `AssistantHook.page/1` makes an
  atom from a `AlterneraWeb.*` LiveView module name, a finite set.
- **Request step bodies (5)** — `ContentCoding` writes the decoded body to
  `"<path>.decoded-<unique integer>"` beside a `{:file, path, size}` handle
  and removes it on failure; `Request.read_prefix/2` reads such a handle's
  path. Handles are made only by `BodyTee` and `Proxy.BodySpool` (see
  "Body handles" in the third pass).
- **Assistant turn files (11)** — `Assistant.Paths` builds the scratch
  directory, the turn's prompt and MCP config files and its stderr log
  from the `:assistant_dir` and log-directory config plus a turn id from
  `Ecto.UUID.generate/0` or the conversation's UUIDv7 primary key, with
  literal suffixes. `Turn` creates, chmods, writes, reads and removes only
  those paths.

## Fifth pass (2026-10-31)

The audit listed 18 findings beyond the baseline on `main`. All were false
positives, so none changes the code.

- **Assistant history (5)** — `Paths.history_dir/1` is built from the
  `:assistant_dir` config and the conversation's UUIDv7 primary key.
  `Paths.history_path/2` adds `agent_session_id`, which `ConversationServer`
  mints with `Ecto.UUID.generate/0` on the first turn and stores through
  `Conversation.set_agent_session`. No screen or API sets it: the only client
  is the server, as the system actor, and the resource is not exposed through
  JSON:API. A CLI backend reports its own session id, but `Turn.Api`, the only
  reader and writer of the path, echoes the id it was given.
- **Atom (1)** — `UiForms.tool_for/1` builds `:"update_tenant_#{group}"` from
  `Tenant.settings_field_groups/0`, a list in the code. The `field` argument
  only picks a group.
- **Body handles (2)** — `CallInputs.read_bodies/1` and `Runner.read_result/3`
  read the path of a `{:file, path, size}` handle. Stored settings are JSON and
  cannot hold a tuple; see "Body handles" in the third pass.
- **Response cache (7)** — `ResponseFill` works under
  `{storage}/tenants/<tenant>/cache/<hash>/`. The tenant is an internal id, the
  directory is a truncated SHA-256 of the store's reference and the file name
  is a unique integer, so the cache's keys never reach a path. `pin/2` links to
  a path from `BodyStorage.generate_file_path/4`, and the sources are this
  module's own spill files.
- **Sweeper (1)** — `Store.Sweeper.wipe_spill_dirs/0` removes what
  `Path.wildcard/1` finds under the storage root; the root comes from config.
- **SQL (1)** — `PipelineTests.latest_results/2` is a literal query, with the
  tenant and the pipeline ids bound as `$1` and `$2`.
- **Raw HTML (1)** — `Assistant.Markdown.to_html/2` marks its output safe, and
  this one was worth reading, since the agent's text can carry what recorded
  traffic talked it into. `clean/2` keeps only `@allowed` tags and drops their
  attributes, and raw HTML comes back as its source text. `UserDocs.Html`
  escapes text and attribute values. The one attribute that survives is a
  link's `href`, and `AppLinks.agent_link/2` accepts only an `app:` path it can
  resolve to a route of the agent's own tenant. A test covers `<script>`.

## Sixth pass (2026-11-09)

Issue #435 listed 24 findings beyond the baseline. Sobelow 0.15 to 0.18.1,
upgraded in the same change, added 14 more from new checks (`RCE.Compile`,
`DOS.ModuleConcat`, `Config.TLSVerify`) and from `~s` sigils it now reads.
10 were removed from the code, 1 is skipped as deliberate, and 27 are false
positives, now in the baseline. The 19 baselined entries the scan no longer
reports were dropped.

- **Removed from the code (10)** — literal SQL held in a local variable
  (`ClientLimits.usage/3` and `reset/3`, `ClientForm.request_stats/2`) and
  the two queries `Partition.RowCounts` assembled from module attributes are
  now module attributes themselves. `ExchangeSnapshot` and the SDK's
  `Plugin.Test.Host.recorded_body/2` look a side's field names up in a literal
  map instead of building `:"#{side}_…"` atoms.
- **TLS (1, skipped)** — `InternalHttpClient.connect_opts(:https, …)` sets
  `verify: :verify_none` on the tunnelled leg, which ends at the proxy's own
  forced interception, never at the service; its moduledoc ("TLS") says why.
  The new `Config.TLSVerify` check rates it high, which would fail the PR
  scan, so the clause carries `# sobelow_skip ["Config.TLSVerify"]`.
- **SQL (10)** — `Partition.Manager` drops and deletes from names built by
  `Partition.Naming` (see "SQL.Query" above). `Revisions.whole_version_exists/3`
  is called with literal column names and placeholders. `Store.Persistent`'s
  `query/3`, `execute/3` and `query!/2` take SQL its clients build from
  literals and generated `$N` placeholders. `ClientLimits.Flusher` builds
  `($1, …)` tuples from row indexes, and `Plans.query/2` is a wrapper whose
  clients pass literals. Every value is bound.
- **Generated modules (6)** — `Pipelines.Compiler` and `TestsCompiler`
  compile source they generate, writing every value from a pipeline or test
  as a literal with `inspect/2` (`code_literal/1`), and name the module from
  the UUID-cast tenant id and an integer version (see "Worth knowing" above).
  `ExpectedUpdatedAt` concatenates an Ash resource module with `Version`, and
  `VersionHistory` drops the last segment of a paper-trail version module:
  both are modules that exist.
- **Files (6)** — `DataRedactor.StagedFile` rewrites the path
  `HttpExchangeRecorder` hands it, from `BodyStorage.generate_file_path/4`,
  beside it with a literal suffix. `SiteCache` removes the literal `reverse`
  directory under `ssl_certs_dir`. The SDK's `Provisional.Inputs.read_bodies/1`
  reads a `{:file, path, size}` handle (see "Body handles" in the third pass).
- **Atoms (3)** — `AssistantSection.advanced_open?/3` builds form field names
  from `TenantConfig.api_backends/0`, a list in the code.
- **Raw HTML (2)** — `DocsLive` renders the user guide that `UserDocs`
  compiles at build time from `docs/user/*.md`, and its Makeup stylesheet.

## Seventh pass (2026-12-04)

Issue #726 listed 99 findings beyond the baseline. Sobelow 0.18.1 to 0.19.0,
upgraded in the same change, accounts for 20 of them: `DOS.Regex`, a new
check, flags every `Regex.compile/1` of a pattern that is not a literal. 5
were removed from the code and 94 are false positives, now in the baseline.
Two more sites were hardened although the scan still reports them. The 5
baselined entries the scan no longer reports were dropped.

A pattern a tenant writes is compiled outside `RegexCache`'s table, so it
never grows it, and matched under a match limit: 100,000 steps through
`RegexCache.match_compiled?/2`, `run_compiled/2`, `spans/2` or `replace/3`
and in `Transform.Regex.safe_replace/3`, which walks the matches the same
way; 1,000,000 per line in `Pipelines.Explore.Grep`, which runs `:re.run/3`
itself. PCRE refuses a pattern past its compiled-size limit.

- **Removed from the code (5)** — `ApiExamples.SaveAs` looks a side's
  stored-body fields up in a literal map instead of building
  `:"#{side}_…"` atoms, as the sixth pass did for `ExchangeSnapshot`.
- **Hardened (2)** — `BodySpool.remove_edited/2` globs the tenant's date
  directory for `<exchange>-held-<side>-edited-<name>_*`. Its only client,
  the Script plugin, passes a unique integer, but it now refuses a name
  that is not digits, as `open_edited/2` already did, so a later SDK client
  cannot widen the glob. `Resources.Orphans` counts the rows of a table it
  read from `information_schema`, and now quotes it with
  `TenantCleanup.quoted/1`, which refuses a name that is not an identifier.
- **Regex, tenant patterns matched under the limit (11)** — the request
  and response assertions (`RequestBodyAssertion`, `RequestHeaderAssertion`,
  `RequestUrlAssertion`, `ResponseHeaderAssertion`), `IgnoreRuleMatcher`'s
  text-line rule, `BodyPatterns` (masking and redaction: a pattern that hits
  the limit withholds the whole body), `Conventions.compile_pattern/1`
  (at most 200 bytes, no backreferences) and `Transform.Regex.safe_replace/3`
  (it walks the matches under the same limit before replacing).
  `Testing.Explore` and `Pipelines.Explore.Grep` search with a pattern from
  the UI or an MCP client: lines are cut (`@line_cap`, 2,000 bytes), each
  match is limited and the search stops at a time budget. `RegexCache`
  itself is the helper.
- **Regex, compiled to validate (5)** — `Tenant`'s pattern-list
  validation, `FlowCheck.regex_error/1`, `Configuration.Overrides.compile_all/1`,
  `Review.validate_body_rule/1` and `SettingsTab.parse_text_line_pattern/1`
  compile a pattern only to refuse or drop one that does not compile; what
  they keep is matched as above.
- **Regex, built from escaped text (4)** — `IgnoreRuleMatcher`'s field and
  header wildcards and `SimilarityMatcher.matches_pattern?/2` run the text
  through `Regex.escape/1` before turning `\*` into `.*`; `Refs.retarget_at/5`
  wraps an escaped name in literal clauses of `template_form/1`.
- **Plugin host kinds (11)** — `PluginHosts`, `Cluster`, `Refresher`,
  `Starter` and `Supervisor` name a kind's registries, `:pg` scope, tables
  and processes with `Module.concat(kind, …)`. `kind` is the plugin module
  the Camel or Command package's application starts its supervisor with,
  carried in process state from there: a fixed set of names.
- **Body handles (11)** — `Plugin.JsonDoc` (3), `Request.read_prefix/2` and
  `ContentCoding` (5, the fourth pass's sites at new lines),
  `BodyRewrite.encode_streamed/3`, `Runner.remove_partial/1` and
  `BodySpool.remove_edited/2` open,
  decode beside, or remove the path of a `{:file, path, size}` handle or a
  record id made from the door's exchange id, a literal side and a unique
  integer (see "Body handles" in the third pass).
- **WebAssembly files (12)** — `Port.Compiler` writes each module's bytes
  and its compiled form as `<sha256 hex>-<fingerprint>-<integer>` under
  `alternera_wasm_cache-<pid>-<integer>` in `:cache_dir` or the system's
  temporary directory; `remove_stale/3` removes only names `File.ls/1`
  finds there with that prefix that `File.lstat/1` shows are directories of
  this node's uid. `Port.discard/1` removes the path `compile/2` returned.
  `Modules.read/2` reads a language plugin's own `priv/<lang>.wasm`,
  `Binary.hash/2` the host program at `ALTERNERA_WASM_HOST_PATH` or under
  `priv/native`, and `Pool.proc_rss/1` `/proc/<os_pid>/status` for a process
  it started.
- **Uploads (4)** — `ApiDefinitionsTab`, `ApiDefinitionItem`,
  `ResourcesLive` and the WASM `StepEditor` read the path
  `consume_uploaded_entries/3` hands its callback, LiveView's own temporary
  file; the client's file name is only logged.
- **Fixed and configured paths (11)** — `Agent.Claude.suggest/5` writes its
  prompt under `Paths.suggest_dir/0`, named by a unique integer.
  `HeldDiskBudget` creates the storage root from config, `MemoryPressure`
  reads two literal cgroup files, `ChildProcessCpu` reads
  `/proc/<pid>/stat` for numeric entries of `/proc`, `PipelineProfiles` the
  WASM module plugin's example from its app directory, and `Host.open_port/3`
  creates the directory of a host entry's `log_path`, which only the
  operator's config sets (the default is built from checked slugs and names).
- **SQL (10)** — `DeletedVersionPruner` interpolates table names from its
  `@tables` attribute; `ApiDefinitions.revision_column/4` and
  `ApplyRelease.earlier_pins/3` are private and called with literal columns;
  `ApiDefinitionImport.sites/1` is a literal query. `ResourceRecords`,
  `TenantSweeper` and `Orphans` name tables from the compiled resource
  registry or `information_schema` through `TenantCleanup.quoted/1`, and
  `Resource.Migrations.migrate/3` creates `"resources_<package id>"`, an id
  checked against `^[a-z][a-z0-9_]{0,30}$` at compile time and again
  before the query. Every value is bound.
- **Compile time and test kits (9)** — `PluginToolSpecs` makes atoms at
  compile time from the build's own plugins' tool names, which must match
  `^[a-z][a-z0-9_]*$`. `Resource.Domain.__using__/1` reads the package's
  `docs:` file; the Spark transformers `AddVersions` and `AddReferenceKeys`
  concatenate a listed resource with `Version` and build a
  `<relationship>_<key>` atom from the DSL. `Resource.Test.Contract` (3)
  and `Resource.UI.Test.Host` run only in a package's own tests.
- **Raw HTML (3)** — `ApiDefinitions.Traffic` and `Script.JsonEdits` call
  private functions of their own named `raw`, which read or write body
  text; neither makes HTML. `ResourcesLive.render_cell/2` marks safe the
  rendered output of a cell module a resource package declares, whose HEEx
  has escaped the record's values.
- **Attachment download (1)** — `AssistantAttachmentController` serves an
  attachment only to the conversation's own user, an image inline only with
  the media type `Attachments.signature/1` reads from its bytes (PNG, JPEG,
  GIF or WebP, never SVG or HTML), always with `nosniff` and
  `default-src 'none'; sandbox`; PDFs and text are downloads.
- **Decompression (1)** — the gzip and deflate clause of
  `Compression.streaming_decompress_chunk/2` has no output cap of its own.
  Traffic reaches it only through `streaming_decompress_chunk_capped/3`,
  in 16 KiB input slices, which stops past the cap; the one direct client
  checks the brotli encoder's own output.
- **Hash (1)** — `ApiDefinitions.library_name/2` takes six hex characters
  of an MD5 of a namespace only to tell generated definitions' names
  apart.

## Eighth pass (2026-12-27)

Issue #13 listed 65 findings beyond the baseline on 2026-12-27, and
`FlowCompareTools` and `Proxy.DraftCall`, merged the same day, added one
each. All 67 were traced to their origin and are false positives, now in
the baseline. The 12 baselined
entries the scan no longer reports were dropped, 8 of them because their
package moved to its own repository.

- **SQL, literal queries (18)** — `Alerts.Book` (`admins/1`),
  `Alerts.Preview` (`minutes/2`), `Alerts.Watcher` (4), `Intakes.Mail`,
  `Proxy.ClientUse` (module attributes), `Proxy.DraftCall.first_used/1`,
  `ClientUse.Flusher.sweep/3`,
  `Work.Tasks`, `FeatureUse`, `AlertRulesLive` and
  `HandlesClientKeys.Create` run a text written in the module. The two in
  `Landscape.KeyExchangeInventory` build theirs from tuples in its own
  attributes, and `Alerts.RecentCalls` and `Landscape.Calls` from their own
  column expressions; the only argument is a `bucket` guarded to `:hour` or
  `:day`.
- **SQL, a name from a fixed set (6)** — `Alerts.Book.changed_by/4`,
  `AlertTools.name_of/3`, `EnvironmentGit.record/6`,
  `ConnectionKeyExchange.read/3`, `RequestEnvironment.load/2` and
  `TenantCleanup.delete/2` name a table or a column prefix. Each comes from
  a literal at the caller, a guard, a map of literals, or (the last) the
  compiled registry through `quoted/1`.
- **SQL, built from parts (2)** — `Alerts.Preview.narrowing/2` joins
  literal conditions, numbers their placeholders and binds what the rule
  holds; `ClientUse.Flusher.run_sql/2` gets literal targets and types,
  generated `$N` placeholders and an integer limit from config.
- **SQL, quoted identifiers (2)** — `Resources.Orphans` drops a schema and
  counts tables it read from `information_schema`, quoted by
  `quote_ident/1`, which doubles a `"`. Dropping needs a super admin.
- **Git releases (10)** — `Pipelines.Git` works in a directory named by 12
  random bytes under the system's temporary directory, mode 0700. The
  paths of a release that is written pass `release_path?/1`
  (`Path.safe_relative/1` and a first segment from `@release_paths`), and
  those paths are removed from the checkout first, so a link on the branch
  is not written through. A release that is read takes its paths from
  `git ls-tree`, and one holding a link or a submodule is refused.
- **Assistant history (5)** — `Turn.Api.save/3` and `remove_stale/1` write
  `<assistant_dir>/history/<conversation id>/<session id>.json`; the server
  makes both ids.
- **Other files (2)** — `InstallationSettings` reads the `${file:…}` the
  operator wrote in the installation's YAML file; `FilesPanel` reads the
  temporary file LiveView hands `consume_uploaded_entry/3`.
- **Atoms (4)** — `Importer.included/3`, `VersionTools.import_choices/1` and
  `FlowCompareTools` build atoms from literal keys or `Importer.groups/0`;
  `InstallationSettings.defaults/1` from the settings the build's own
  plugins declare.
- **Regex (2)** — `SettingOverrides.compile_all/1` compiles a masking
  pattern only to refuse one that does not compile (`BodyPatterns` matches
  it under the limit, see the seventh pass); the Spark formatter's is made
  of escaped names from config, at format time.
- **Hash (4)** — SHA-1 is what RFC 6455 defines `Sec-WebSocket-Accept` as.
  The MD5s in `SpecContext` and `Markdown` (2) tell texts apart and make
  element ids.
- **Not HTML (4)** — `DraftMerge.Steps` calls a private function of its own
  named `raw`, which reads a step's map.
- **HTML (4)** — `Markdown.to_html/2` serialises an allowlist of tags and
  no attributes but its own, every text escaped and links limited to
  `http(s)` and in-app paths. `Avatar.icon_markup/1` looks up fixed SVG.
  The invitation in `PeopleLive.Show` is `GuestLogins.invitation_html/3`,
  which escapes every value. `PersonMail.html/2` escapes its text before
  it links addresses, and an address ends at any quote.
- **Responses (4)** — `DocumentController` sends a file as an attachment,
  its media type only when it is a plain `type/subtype`.
  `PictureController` serves the type `PictureFile` read from the bytes
  (PNG, JPEG, or an SVG rebuilt from an allowlist). Both send `nosniff`
  and a `default-src 'none'; sandbox` policy.
