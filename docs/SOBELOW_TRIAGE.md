# Sobelow Low-Threshold Triage

**Date**: 2026-08-10 (baseline extended 2026-08-11)
**Scope**: all 196 findings from the weekly low-threshold audit
(`.github/workflows/sobelow-audit.yml`, scan of 2026-08-09, issue #62)
**Outcome**: 194 false positives (fingerprinted in `.sobelow-skips`), 2 genuine
vulnerabilities (fixed — see "Genuine findings").

Rebasing onto the compiled-matching work (#81) re-surfaced 12 findings whose
call sites had been rewritten — the content-based fingerprints behaving as
intended. All 12 are instances of patterns already triaged below: allowlisted
operator atoms (`operator in ["equals", "starts_with"]`) and the per-tenant
compiled-module atoms in `rules_compiler.ex` / `tests_compiler.ex`, literal-key
`get_field/2` lookups (all 15 call sites pass string literals), and the
recorder / forwarder / `search_live` file sinks at shifted line numbers. They
are now in the baseline, which holds 207 fingerprints.

This supersedes the triage section of `docs/SOBELOW_SCAN_RESULTS.md`, which is a
2026-02-14 snapshot whose "likely false positive" claims were never verified
call-site by call-site.

## How the scans relate

| Scan | Threshold | Fails build on | Skips honored |
| --- | --- | --- | --- |
| PR CI (`elixir.yml`) | medium (`.sobelow-conf`) | high | yes |
| Weekly audit (`sobelow-audit.yml`) | low | never (opens an issue) | yes, via `.sobelow-skips` |

The weekly audit had posted the same ~200 findings 13 times without triage.
Every finding present on 2026-08-09 is now fingerprinted in `.sobelow-skips`, so
the audit issue means "something new appeared". Fingerprints are content-based:
rewriting a flagged call site re-surfaces it even though the file and check are
unchanged. Regenerate the baseline only after triaging what changed:

```
mix sobelow --threshold low --exit low -i Config.CSP,Config.HTTPS --mark-skip-all
```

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
- `BodyStorage.retrieve_body/1` and `delete_body/1` refuse and log otherwise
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
`test/reactive_proxy/proxy/body_tee_test.exs`).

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
value is bound; `partition/migration.ex` and `partition_maintenance_worker.ex`
additionally `Ecto.UUID.dump/1` their ids, which raises on a non-UUID. The
LiveView findings (`observatory_live.ex`, `tenant_show_live.ex`,
`proxy_users_tab.ex`) interpolate nothing user-supplied; browser params reach
these queries only as bound parameters or after allowlist validation.

Not exploitable today, but noted: `Manager.create_tenant_partition/2` splices a
full `tenant_id` into `FOR VALUES IN ('...')` under only an `is_binary/1` guard,
and `Naming.short_tenant_id/1` slices 8 characters without checking they are hex.
Both are safe because every caller passes a DB-typed uuid. Validating once at
the partition entrypoints would make that local rather than caller-dependent.

### DOS.StringToAtom / DOS.BinToAtom — 47 findings

- **Test-only helpers (14)** — `start_test_instance/*` in `authenticator.ex`,
  `rate_limit_manager.ex`, `settings_cache.ex`, `certificate_manager.ex`,
  `routing_rule_engine.ex`, `stream_buffer.ex`. Guarded `when is_pid(test_pid)`,
  id is `:erlang.phash2/1`, callers exist only under `test/`.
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

Worth knowing, not a vulnerability: `rules_compiler.ex` and `tests_compiler.ex`
mint a module atom per `(tenant, version)`. That grows with every rule/test
recompile for the life of the node and is never reclaimed. Purging superseded
`ReactiveProxy.CompiledRules.Tenant*_v*` modules after activation would bound it.

### RCE.CodeModule — 1 finding

`release.ex:42` evaluates `priv/repo/seeds.exs` from the release's own `priv`
dir, invoked by an operator via `bin/reactive_proxy eval`. The path is fixed and
the file is baked into the image; anyone who can rewrite it already has code
execution.

## Follow-ups not addressed here

Surfaced during triage, out of scope for this pass:

- `search_live.ex` falls back to `SystemActor` when `current_tenant` is nil,
  which would bypass tenant scoping for an exchange fetched by id. Confirm
  `current_tenant` is always assigned.
- `CertificateManager.build_tenant_cert_directory/2` interpolates `cert_id`
  without uuid validation; reachable from `certificates_tab`'s `select_domain_cert`.
  Only public leaf certs are served, so the impact is listing another
  directory's `.pem` files.
- Validate the tenant segment in `BodyStorage.cleanup_tenant_files/1` and
  `Partition.Naming.storage_path/3` (both feed `rm_rf`) the way
  `generate_file_path/4` already does.
- `within_storage_root?/1` compares expanded path strings, which normalises
  `..` but does not resolve symlinks. A symlink *inside* the storage root
  pointing outside it would pass containment and then be followed by
  `File.read`. Nothing plants such a link today — `generate_file_path/4` only
  writes real files, and its tenant and URL-derived segments are UUID-cast and
  regex-sanitised — so this is a defence-in-depth gap rather than a live hole.
  Closing it means resolving the real path (walking `File.lstat/1`, or a NIF)
  before the prefix check.
