# Security Audit Report

**Date:** 2025-12-31
**Scope:** Full codebase scan for bugs and security vulnerabilities
**Last Updated:** 2026-09-07

> **Status of this document:** a dated record of one audit and the work that
> followed it, not a live view of the codebase. Every finding below has been
> resolved. `file:line` references are as of writing and have drifted; treat
> them as pointers to the module, not the line.

---

## Remediation Status

| Issue | Status | Fix Description |
|-------|--------|-----------------|
| LIKE Pattern Injection | **FIXED** | Added `escape_like_pattern()` to URL filter in `search_live.ex:2702` |
| XSS via innerHTML | **FIXED** | Added `escapeHtml()` function and URL sanitization in `app.js` |
| Missing Tenant Isolation | **FIXED** | Added `validate_tenant_access/2` with membership check in `ash_json_api_router.ex` |
| Unauthenticated Webhooks | **FIXED** | Route requires an API key (`:api` pipeline); the token is resolved only inside the caller's tenants; unknown tokens are rate limited per client IP via `AuthRateLimiter` (`webhook_controller.ex`) |
| Unprotected Integer Parse | **FIXED** | Created `SafeParams` module and updated critical LiveViews to use safe parsing |
| Open Redirect | **FIXED** | Added same-origin validation in `tenant_switch_controller.ex` |
| Path Traversal | **FIXED** | Added UUID format validation for tenant_id in `body_storage.ex` |
| TOCTOU Temp Files | **FIXED** | Replaced timestamp with UUID for temp directories in `certificate_helper.ex` |
| Certificate Serial Race | **FIXED** | Resolved differently: the serial file was removed and each leaf gets a random 128-bit serial in `certificate_manager.ex` |
| Code Injection | **FIXED** | Added `sanitize_for_comment()` to escape test name/id in `tests_compiler.ex` |
| ReDoS Risk | **MITIGATED** | Erlang VM has built-in `match_limit` protection; added explicit detection in `regex_cache.ex` |
| Atom Table Exhaustion | **FALSE POSITIVE** | Tenant creation is admin-only; atoms bounded by tenant count |
| authorize?: false overuse | **COMPLETE** | Phase 1-4 complete. SystemActor pattern, redundant removals, current_user in LiveViews, and Tenant actor policies for MCP tools |
| Certificate Download Auth | **FIXED** | Added RequireAuthenticatedUser plug, moved tenant cert routes to authenticated pipeline |
| Error leakage via `inspect/1` | **FIXED** | Nine user-facing flash messages made generic; the five sites that were not logging now record the full error with context |
| Shared signing secrets in version control | **FIXED** | `.env.example`'s `SECRET_KEY_BASE` and `TOKEN_SIGNING_SECRET` are named placeholders; `config/dev.exs` no longer carries literals either — `config/runtime.exs` generates a per-checkout key into gitignored `.dev_secrets/`; `ADMIN_EMAIL`, `ADMIN_PASSWORD` and `JWT_SECRET` removed, as nothing read them |
| Auth-profile token fetches recorded in cleartext | **FIXED** | The fetch marks itself `redact_credentials` on its internal token; `Proxy.CredentialRedaction` redacts the `Authorization` header, the grant's credential fields and the returned tokens before the row is stored, whatever the tenant's settings. See §4. |

---

## Critical Issues

| Issue | Location | Description | Status |
|-------|----------|-------------|--------|
| **LIKE Pattern Injection** | `search_live.ex:2702` | URL filter not escaped with `escape_like_pattern()` | **FIXED** |
| **XSS via innerHTML** | `app.js:1161-1173` | Notification message/linkText directly interpolated | **FIXED** |
| **Missing Tenant Isolation** | `ash_json_api_router.ex:28-43` | API extracts tenant_id from URL without ownership check | **FIXED** |
| **Unauthenticated Webhooks** | `webhook_controller.ex` | No rate limiting, no tenant scoping of the token lookup | **FIXED** |
| **Atom Table Exhaustion** | Multiple files (50+ locations) | `String.to_atom()` with dynamic tenant/user data | **FALSE POSITIVE** |
| **Certificate Serial Race** | `certificate_manager.ex:839-851` | No atomic lock on serial file during signing | **FIXED** |

---

## High Severity Issues

| Issue | Location | Description | Status |
|-------|----------|-------------|--------|
| **ReDoS Risk** | `regex_cache.ex:123` | User regex patterns - mitigated by Erlang's built-in match_limit | **MITIGATED** |
| **Code Injection** | `tests_compiler.ex:539,582` | Unsanitized test name/id in generated comments | **FIXED** |
| **Path Traversal** | `body_storage.ex:495` | Unvalidated binary accepted as tenant_id | **FIXED** |
| **Open Redirect** | `tenant_switch_controller.ex:48-68` | Referer-based redirect without host validation | **FIXED** |
| **TOCTOU in Temp Files** | `certificate_helper.ex:14-17` | Timestamp-only temp directory naming | **FIXED** |
| **Unprotected Integer Parse** | 15+ LiveView handlers | `String.to_integer()` crashes on invalid input | **FIXED** |
| **Certificate Download Auth** | `router.ex:45-59` | Weak tenant validation for downloads | **FIXED** |

---

## Medium Severity Issues

| Issue | Location | Description | Status |
|-------|----------|-------------|--------|
| **authorize?: false overuse** | ~100 LiveView locations | Bypasses Ash policy enforcement | **COMPLETE** |
| **Missing Error Logging** | 30+ file operations | Silent failures in `File.rm()` calls | **FIXED** |
| **ETS Race Conditions** | `protocol_upgrader.ex:244-265` | Check-then-create pattern for ETS tables | **FIXED** |
| **Hardcoded Dev Secrets** | `dev.exs`, `test.exs`, `.env.example` | Secrets in version control | **FIXED** (`.env.example`, `dev.exs`); by design in `test.exs` |
| **Error Leakage** | Multiple LiveViews | `inspect(error)` shown to users in flash messages | **FIXED** |
| **GenServer State Bloat** | `routing_rule_engine.ex:88-91` | `request_rules` map grows without cleanup | **ALREADY FIXED** |

---

## Detailed Findings

### 1. SQL Injection / Query Vulnerabilities

**LIKE Pattern Injection in Search**
- **File:** `lib/alternera_proxy_web/live/search_live.ex:2702`
- **Issue:** URL filter parameter directly interpolated into ILIKE pattern without escaping
- **Vulnerable Code:**
  ```elixir
  |> apply_if(filters["url"], fn q, url ->
    where(q, [e], ilike(e.url, ^"%#{url}%"))
  end)
  ```
- **Fix:** Use `QueryBuilder.escape_like_pattern(url)` like other filters do (lines 2712-2743)

### 2. Cross-Site Scripting (XSS)

**innerHTML with User Data in Notifications**
- **File:** `assets/js/app.js:1149-1173`
- **Issue:** `message` and `linkText` directly interpolated into innerHTML
- **Vulnerable Code:**
  ```javascript
  notification.innerHTML = `
    <div class="flex items-start">
      <div class="flex-1">
        <p class="text-sm font-medium">${message}</p>
        ${linkHtml}
      </div>
    </div>
  `;
  ```
- **Fix:** Use `textContent` for text or implement HTML escaping function

**Colorize Functions with innerHTML**
- **Files:** `assets/js/app.js:624-653, 677-710, 728-736`
- **Issue:** While colorize functions escape `&`, `<`, `>`, edge cases could bypass escaping
- **Recommendation:** Consider using DOMPurify for sanitization

### 3. Authentication & Authorization

**Missing Tenant Isolation in API Router**
- **File:** `lib/alternera_proxy_web/ash_json_api_router.ex:28-43`
- **Issue:** Tenant ID extracted from URL path without verifying user membership
- **Risk:** Authenticated user could access any tenant's resources by changing tenant_id in URL

**Unauthenticated Webhook Endpoint** - FIXED
- **File:** `lib/alternera_proxy_web/controllers/webhook_controller.ex`
- **Issue:** Token lookup without rate limiting and without tenant scoping (any tenant's API key plus a known token ran the scenario). The lookup was also tenant-less against an attribute-multitenant resource, so it failed on every call.
- **Risk:** Token enumeration, brute force, cross-tenant scenario triggering
- **Fix:** The route stays in the `:api` pipeline (API key required). The token is looked up only inside the tenants the caller may act in; unknown or foreign tokens count as failed authentication attempts against the client IP through `AuthRateLimiter` and a blocked IP is answered `429`. The response carries the real `ScenarioExecution` id(s).

**Certificate Downloads Without Proper Auth** - FIXED
- **File:** `lib/alternera_proxy_web/router.ex:45-59`
- **Issue:** Certificate routes outside authenticated session block
- **Risk:** Users could download other tenants' certificates
- **Fix:** Created `RequireAuthenticatedUser` plug and moved tenant-specific certificate routes to `browser_authenticated` pipeline. Public CA cert download remains accessible without login.

**authorize?: false Usage** - COMPLETE
- **Scope:** ~110 occurrences across LiveView modules and MCP tools
- **Issue:** Disables Ash policy enforcement, bypassing authorization checks
- **Remediation Phases:**

  **Phase 1: SystemActor Pattern (COMPLETE)**
  - Created `AlterneraProxy.SystemActor` struct for internal operations
  - Added `bypass actor_attribute_equals(:system, true)` to resources
  - Replaced all `actor: :system, authorize?: false` with `actor: SystemActor.new()`
  - Files: `test_executor.ex`, `tests_runtime.ex`, `test_matcher.ex`, etc.

  **Phase 2: Remove Redundant Patterns (COMPLETE)**
  - Removed `authorize?: false` where `actor: current_user` already passed
  - Files: `routing_rules_live/index.ex` (now `pipelines_live/index.ex`), `scenarios_tab.ex`, `tests_list_tab.ex`, `web_socket_messages_tab.ex`
  - 11 locations fixed

  **Phase 3: Add actor: current_user (COMPLETE)**
  - Replaced `SystemActor.new()` with `actor: current_user` in all authenticated LiveViews
  - Fixed ~35 locations across:
    - `tenant_show_live.ex` - all helper functions now pass current_user
    - `certificates_live.ex` - tenant/membership lookups, certificate operations
    - `tests_live.ex` - test compilation tasks
    - `tests_live/editor.ex` - environment/variable loading
    - `search_live.ex` - uses current_user when available, SystemActor fallback for edge cases
    - `proxy_monitor/applied_rules_tab.ex` - rule execution loading
    - `tenant_show/*.ex` tabs - variables, users, api, certificates
  - Remaining legitimate `SystemActor` uses:
    - `data_tab.ex` - background async Tasks without socket context
    - `search_live.ex` - defensive fallback when no user context available

  **Phase 4: MCP Tools Tenant Actor Policies (COMPLETE)**
  - MCP tools use API key authentication where the actor is a `Tenant` struct
  - Added `actor_attribute_equals(:__struct__, AlterneraProxy.Accounts.Tenant)` bypass policies to all MCP-accessed resources
  - Policy explicitly checks `tenant_id == ^actor(:id)` ensuring API keys can only access their own tenant's data
  - This is MORE secure than `authorize?: false` - it enforces tenant isolation at the policy level
  - Resources updated:
    - `testing/test.ex` - Tenant can access its own tests
    - `testing/test_execution.ex` - Tenant can access its own test executions
    - `testing/scenario.ex` - Tenant can access its own scenarios
    - `proxy/http_exchange.ex` - Tenant can access its own HTTP exchanges
    - `routing_rules/routing_rule.ex` (now `pipelines/pipeline.ex`) - Tenant can access its own routing rules
    - `routing_rules/rule_execution.ex` (now `pipelines/pipeline_execution.ex`) - Tenant can access its own rule executions
  - Removed `authorize?: false` from all MCP tool Ash calls:
    - `mcp/testing_tools.ex` - 19 occurrences
    - `mcp/rules_tools.ex` (now `mcp/pipelines_tools.ex`) - 8 occurrences
    - `mcp/proxy_tools.ex` - 2 occurrences

### 4. Sensitive Data Exposure

**Hardcoded Secrets in Config** - FIXED for `.env.example` and `dev.exs`, BY DESIGN in `test.exs`
- **Files:** `config/dev.exs`, `config/test.exs`, `.env.example`
- **`.env.example`:** carried a real generated `SECRET_KEY_BASE`, so every clone
  following the README's `cp .env.example .env` shared one signing secret. Both
  secrets are now named placeholders with the generation command beside them,
  and `ADMIN_EMAIL` / `ADMIN_PASSWORD` / `JWT_SECRET` were removed outright —
  nothing under `config/` or `lib/` ever read them.
- **`dev.exs`:** carried literals too — and `secret_key_base` was byte-identical
  to the value scrubbed from `.env.example`, so scrubbing one file alone changed
  nothing. Neither documented setup path reads those variables: both run
  `MIX_ENV=dev`, and `runtime.exs` only demands them under
  `config_env() == :prod`, so `dev.exs` was the copy actually in use. Since the
  dev endpoint binds `0.0.0.0` with `check_origin: false`, anyone who had read
  this repository knew the key signing every default dev instance's session
  cookies and could forge one. Rotating the literal would not have helped; the
  replacement would be equally public. `config/runtime.exs` now resolves both
  from the environment in dev as well, and when a variable is unset generates a
  key per checkout into `.dev_secrets/`, which is gitignored. Cloning and
  running `mix phx.server` still needs no setup.
- **`test.exs`:** the literals stay, by design. `config/test.exs` is not
  reachable over a network and tests want a fixed key.
- **Production was never exposed** in any of these: `config/runtime.exs` raises
  when `SECRET_KEY_BASE` or `TOKEN_SIGNING_SECRET` is missing rather than
  falling back.

**Auth-Profile Token Fetches Recorded in Cleartext** - FIXED
- **Files:** `lib/alternera_proxy/testing/auth_token_fetcher.ex`,
  `lib/alternera_proxy/proxy/credential_redaction.ex`
- **Finding:** `AuthTokenFetcher` issues its internal token with
  `record_exchange: true`, so the token fetch is recorded like any other
  exchange. For an OAuth2 client-credentials or password grant the request body
  is form-encoded and carries the `client_secret` or the `password`. Nothing
  removes it by default — `redaction_enabled` is off and both
  `redact_body_patterns` and `mask_body_patterns` are empty — so those
  credentials sit in `http_exchanges` in cleartext, readable by anyone who can
  read that tenant's traffic. The profile's own copy is encrypted in the vault;
  the recording of it being used is not.
- **Mitigation today, all opt-in:** `redaction_enabled` plus a
  `redact_body_patterns` entry removes the value before storage;
  `ignored_hosts` keeps the fetch from being recorded at all. Note that
  `mask_body_patterns` is *not* a mitigation for this — for an HTTP body
  `DataMasker` is a display filter, so masking hides the secret in the UI and
  leaves it on disk.
- **Fix:** the internal fetch knows it is carrying credentials, so it says so.
  `AuthTokenFetcher` passes `redact_credentials: true`, which rides the
  internal token into the recording ctx, and `Streaming.Recording` applies
  `Proxy.CredentialRedaction` before the row is stored: the `Authorization`
  header, the credential fields of a form or JSON body and the returned tokens
  become the redaction marker; a body it cannot read in full is replaced
  whole. Documented in `docs/internals/chapters/interception.adoc`.

**Private Keys in Repository** - NOT APPLICABLE
- **Location:** `priv/ssl/` directory
- **Finding as written:** CA and domain private keys should never be in version
  control.
- **Reality:** they never were. `priv/ssl` is matched by `.gitignore`, nothing
  under it is tracked, and `git log --diff-filter=A` finds no commit that ever
  added a file there. No purge or key rotation is or was required.

### 5. Input Validation

**Atom Table Exhaustion** - FALSE POSITIVE
- **Files:** Multiple (70+ locations)
- **Original Concern:** `String.to_atom()` with dynamic data could exhaust atom table
- **Analysis Results:**
  - 22 uses are `String.to_existing_atom` (completely safe)
  - ~25 uses are tenant-based stream atoms (bounded by 9 admin-controlled tenants = ~135 atoms)
  - ~6 uses are UI component props (compile-time constants)
  - XML name atoms have validation (128 char max, XML pattern matching)
- **Why Not a Vulnerability:**
  - Tenant creation requires super admin privileges
  - Current tenant count: 9 (atom limit: ~1 million)
  - Even 10,000 tenants would only use ~150,000 atoms
- **Status:** No fix needed - design is inherently safe

**Unsafe Integer Parsing**
- **Files:** 15+ LiveView handlers
  - `users_tab.ex:134`
  - `applied_rules_tab.ex:215,244`
  - `search_live.ex:736,748,763,802,826`
  - `ssl_errors_tab.ex:141,178`
  - `certificates_live.ex:118-119`
- **Issue:** `String.to_integer()` crashes on invalid input
- **Fix:** Use `Integer.parse()` with pattern matching

**ReDoS (Regex Denial of Service)** - MITIGATED
- **Files:** `regex_cache.ex`, `routing_rule_matcher.ex` (now `pipelines/matcher.ex`), `evaluator.ex`
- **Original Concern:** User-provided regex patterns could cause exponential backtracking
- **Research Findings:**
  - Erlang's `:re` module has **built-in protection** via `match_limit` (default: 10,000,000)
  - When limit is hit, matching stops and returns `{:error, :match_limit}`
  - Worst-case execution: ~116ms with default limit (not infinite hang)
  - OTP team modified PCRE to yield during long matches, preventing VM blocking
- **Testing Results:**
  - Pattern `^(a|a)+$` against pathological input: 116ms max, then limit hit
  - With `match_limit: 100000`: only 1ms before limit hit
- **Current Production Patterns:** Simple literals and wildcards (no dangerous patterns found)
- **Enhancement:** Added explicit `match_limit` detection with logging in `regex_cache.ex`
- **Status:** Low risk - Erlang VM provides adequate protection

### 6. File Operations

**TOCTOU Race Condition in Temp Files**
- **File:** `lib/alternera_proxy/ssl/certificate_helper.ex:14-17`
- **Issue:** Timestamp-only temp directory naming allows race conditions
- **Vulnerable Code:**
  ```elixir
  temp_dir = System.tmp_dir!()
  timestamp = :os.system_time(:second)
  work_dir = Path.join(temp_dir, "cert_gen_#{timestamp}")
  ```
- **Fix:** Use `Ecto.UUID.generate()` or `System.unique_integer([:positive])`

**Missing Error Logging in File Operations** - FIXED
- **Files:** `certificate_manager.ex:185`, `ca_certificate.ex:115`, `streaming_body_collector.ex:639`
- **Issue:** `File.rm()` errors silently ignored
- **Fix:** Added `Logger.warning` for failed file operations (non-critical cleanup)

**Path Traversal Risk**
- **File:** `lib/alternera_proxy/body_storage.ex:495`
- **Issue:** Accepts any binary as tenant_id without validation
- **Fix:** Validate tenant_id format before path construction

### 7. Race Conditions & Concurrency

**Certificate Serial File Race**
- **File:** `lib/alternera_proxy/ssl/certificate_manager.ex:839-851`
- **Issue:** Serial file read/write not atomic during concurrent certificate signing
- **Risk:** Duplicate serial numbers breaking SSL chain validation
- **Fix:** Add file-based lock or use database sequence
- **Status (2026-09-06):** resolved differently — the serial file no longer exists; each leaf gets a random 128-bit serial, so there is nothing to lock

**ETS Table Creation Race** - FIXED (Dead code removed)
- **File:** `lib/alternera_proxy/proxy/protocol_upgrader.ex:244-265`
- **Issue:** Check-then-create pattern for ETS tables
- **Fix:** Removed dead code (`protocol_upgrader.ex`, `protocol_tracking_enhancement.ex`, `protocol_stats_component.ex`) - never integrated into proxy flow

**GenServer State Accumulation** - ALREADY FIXED
- **File:** `lib/alternera_proxy/proxy/routing_rule_engine.ex:88-91`
- **Issue:** `request_rules` map grows to 50,000 entries without TTL
- **Fix:** Already implemented: TTL-based cleanup (10 min), size limit (50K), oldest-first eviction (10%), periodic cleanup (5 min)

### 8. Error Handling

**Error Messages Leaking Implementation Details** - FIXED
- **Files:** `certificate_controller.ex`, `routing_rules_live/index.ex`,
  `tests_live.ex` — nine sites in all
- **Issue:** `inspect(error)` in user-facing flash messages
- **Fix:** Log full errors, show generic messages to users. Five of the nine
  sites had no logging at all, so the leaked `inspect/1` was the only record of
  the failure; those gained a `Logger.error` carrying the error and the id of
  the rule or test it concerned, and four of them were bare `rescue` clauses
  that swallowed the error entirely.

**Silent Error Swallowing** - FIXED
- **Files:** 30+ locations
- **Issue:** Errors caught without logging
- **Fix:** Add `Logger.error()` before all error handling. Listed as "Missing
  Error Logging" in the medium-severity table above. Logging every error is now
  a standing project rule rather than a one-off remediation.

---

## Good Security Practices Found

- Proper LIKE escaping in query_params/headers searches (`search_live.ex:2712-2743`)
- XML name validation before atom conversion (`transformation.ex:121-140`)
- Cloak encryption for sensitive data at rest (`runtime.exs:27-38`)
- Data masking/redaction for sensitive headers (`data_masker.ex`, `data_redactor.ex`)
- Proper file permissions on private keys (0o600)
- Production secrets from environment variables (`runtime.exs:106-173`)
- Error messages don't expose stack traces to users
- Body size limits (100MB) with truncation (`body_storage.ex`)
- UUID-based identifiers for certificates and records

---

## Priority Fixes

### Immediate (Critical)

1. ~~**`search_live.ex`** - Add `escape_like_pattern()` to URL filter~~ - FIXED
2. ~~**`app.js`** - HTML escape message/linkText before innerHTML~~ - FIXED
3. ~~**`ash_json_api_router.ex`** - Validate user has membership in requested tenant~~ - FIXED
4. ~~**`webhook_controller.ex`** - Add rate limiting~~ - FIXED. The route sits behind
   the `:api` pipeline, so it takes an API key; the scenario token is resolved only
   within the caller's tenants, and unknown tokens are rate limited per client IP by
   `AuthRateLimiter`. HMAC token validation was also suggested and is **not
   implemented** — hardening beyond the reported finding, not an open exposure.
5. ~~**`certificate_manager.ex`** - Add file-based lock for serial number~~ — moot, serials are random

### Short-term (High)

1. ~~**All `String.to_atom()` calls**~~ - FALSE POSITIVE (tenant-bounded, admin-only creation)
2. ~~**All LiveView `String.to_integer()`**~~ - FIXED via SafeParams module
3. ~~**`certificate_helper.ex`**~~ - FIXED (uses UUID for temp directories)
4. ~~**`tenant_switch_controller.ex`**~~ - FIXED (same-origin validation)
5. ~~**Remove hardcoded secrets** from .env.example~~ - FIXED (placeholders +
   three unread variables dropped). The dev/test config defaults stay by design;
   `runtime.exs` raises in production rather than falling back to them.

### Medium-term

1. ~~Add regex complexity validation to `regex_cache.ex`~~ - MITIGATED (Erlang has built-in protection)
2. ~~**Replace `authorize?: false` with explicit `actor:` context**~~ - COMPLETE
   - All 4 phases complete (SystemActor, redundant removals, current_user in LiveViews, Tenant policies for MCP)
   - MCP tools now use proper Tenant actor policies with tenant isolation enforcement
3. ~~Add error logging to all file operations~~ - FIXED (Logger.warning added to 3 medium-risk locations)
4. ~~Implement proper ETS table initialization patterns~~ - FIXED (dead code removed)
5. ~~Add TTL-based eviction to GenServer state maps~~ - ALREADY FIXED (routing_rule_engine.ex has full eviction system)

---

## Testing Recommendations

1. Add integration tests for cross-tenant access attempts
2. Add fuzzing tests for input validation
3. Add load tests for race condition scenarios
4. Add security regression tests for fixed vulnerabilities
