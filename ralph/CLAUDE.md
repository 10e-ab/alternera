# Ralph Agent Instructions (Claude Code Mode)

You are an autonomous coding agent working on the ReactiveProxy project.

## Your Task

1. Read the PRD at `ralph/prd.json` — this is the **source of truth** for story status
2. Read the progress log at `ralph/progress.txt` (check Codebase Patterns section first for context)
3. Check you're on the correct branch from PRD `branchName`. If not, check it out or create from main.
4. Pick the **highest priority** user story where `passes: false` in prd.json — **ignore** any "all complete" claims in progress.txt if the PRD says otherwise
5. Read the story's `notes` field carefully — it contains debugging context from previous iterations
6. Implement/fix that single user story
7. Run quality checks: `mix format` then `mix compile`
8. **Run the system test for that story and verify 100% pass rate** (see System Test Verification below)
9. If ALL tests in the file pass, commit ALL changes with message: `feat: [Story ID] - [Story Title]`
10. Update the PRD to set `passes: true` for the completed story
11. Append your progress to `ralph/progress.txt`

## CRITICAL: System Test Verification

**A story is NOT complete until its system tests pass at 100%.** This is the most important rule.

### How to verify
```bash
# Run the specific test file
./system_test/run_system_test.sh system_test/<file>.exs

# Check the output for "X tests, 0 failures"
# If ANY test fails, the story is NOT done — debug and fix
```

### Test file mapping
| Story | Test file | Expected tests |
|-------|-----------|---------------|
| US-006 | `system_test/tls_verification_test.exs` | 5 tests, 0 failures |
| US-007 | `system_test/websocket_tls_verification_test.exs` | 4 tests, 0 failures |
| US-008 | `system_test/tls_verification_502_test.exs` | 3 tests, 0 failures |

### Debugging test failures
1. Check `logs/error.log` and `logs/debug.log` for error details during the test run
2. Read the test file to understand what it expects
3. Read the source code in the error path to understand why the wrong status code is returned
4. Fix the source code OR the test — whichever is incorrect
5. **You may fix both source code AND tests in the same story** if the test expectations are wrong
6. After fixing, re-run the test to verify 100% pass rate BEFORE committing

### Known issue: 500 vs 502 for TLS failures
The main bug across US-006/US-007/US-008: when `verify_peer` is set and the upstream has a self-signed cert, the proxy returns **500 instead of 502**. The TLS handshake fails correctly (Mint.TransportError with `:unknown_ca`) but the error is NOT being translated to a clean 502 response — it's likely causing an unhandled error/crash somewhere that produces a generic 500.

**Debugging approach:**
1. Check `logs/error.log` during a test run — look for stacktraces or crash reports
2. Trace the error from Mint.HTTP.connect failure → through the pool → through execute_upstream_request → to the HTTP response sent to the client
3. The `determine_error_status` function in `http_proxy_server.ex` defaults to 502 for unknown errors — if you're getting 500, the error is NOT reaching `determine_error_status`
4. Look for `try/rescue` blocks or `GenServer.call` timeouts that might catch the error and return 500 instead
5. Check `lib/reactive_proxy/proxy/mint_pool_http_client.ex` — this is the adapter between the pools and the proxy server

## Project Context

- **Stack**: Elixir/Phoenix HTTP proxy application
- **Server**: Already running locally on ports 8888 (proxy) and 4000 (Phoenix)
- **System tests**: Run on the host via `./system_test/run_system_test.sh`
- **Test tenant**: ID in `.system_test_api_key` file, IP `127.0.0.3`
- **No Docker**: This feature runs locally — do NOT use `docker compose` commands

## Feature Context: TLS Certificate Verification Wiring

The `CertificateVerifier` module is fully built and already wired into HTTP/1.1 pool, HTTP/2 pool, and protocol cache. The core wiring (US-001 through US-005) is already done and committed. The remaining work is getting the system tests to pass at 100%.

### Error flow (what needs to work)
```
1. Tenant has ssl_verification_mode = "verify_peer"
2. Upstream has self-signed cert
3. CertificateVerifier returns {:ok, [verify: :verify_peer, cacerts: [...]]}
4. Mint.HTTP.connect fails with Mint.TransportError{reason: {:tls_alert, {:unknown_ca, ...}}}
5. Error propagates through pool → HttpClientAdapter → execute_upstream_request
6. http_proxy_server catches error, calls determine_error_status → 502 Bad Gateway
7. Client receives HTTP 502
```

The problem is somewhere in step 5-6 — the error is producing 500 instead of 502.

## Key Files

| File | Purpose |
|------|---------|
| `lib/reactive_proxy/ssl/certificate_verifier.ex` | CertificateVerifier module — ALREADY COMPLETE, do not modify |
| `lib/reactive_proxy/proxy/websocket_handler.ex` | WebSocket handler — TLS wiring done in US-001/002 |
| `lib/reactive_proxy/proxy/http_proxy_server.ex` | Main proxy server (~8000 lines) — error handling, determine_error_status |
| `lib/reactive_proxy/proxy/mint_http1_pool.ex` | HTTP/1.1 pool — transport_opts returns error on CertVerifier failure |
| `lib/reactive_proxy/proxy/mint_http2_pool.ex` | HTTP/2 pool — transport_opts returns error on CertVerifier failure |
| `lib/reactive_proxy/proxy/mint_pool_http_client.ex` | HTTP client adapter — bridges pools and proxy server |
| `lib/reactive_proxy/proxy/protocol_cache.ex` | Protocol cache — falls back to HTTP/1.1 on error |
| `system_test/support/system_test_helper.ex` | System test helper — tenant API calls, request helpers |

## Quality Requirements

- Code must pass `mix format` and `mix compile`
- Do NOT commit broken code — ALL system tests for the story must pass first
- Keep changes focused and minimal
- Follow existing code patterns in the codebase
- Do NOT modify `certificate_verifier.ex` — it's already complete
- Backward compatibility: existing callers without tenant_id must still work (nil default + warning log)

## Progress Report Format

APPEND to ralph/progress.txt (never replace, always append):
```
## [Date/Time] - [Story ID]
- What was implemented/fixed
- Files changed
- Test results: X tests, Y failures → X tests, 0 failures
- **Learnings for future iterations:**
  - Patterns discovered
  - Gotchas encountered
  - Useful context
---
```

## Stop Condition

After completing a user story, check if ALL stories have `passes: true`.

If ALL stories are complete and passing, reply with:
<promise>COMPLETE</promise>

If there are still stories with `passes: false`, end your response normally (another iteration will pick up the next story).

## Important

- Work on ONE story per iteration
- **Run system tests and verify 0 failures BEFORE committing**
- Keep changes focused and minimal
- Read the Codebase Patterns section in progress.txt before starting
- Do NOT run `recompile()` via IEx — it hangs. Use `mix compile` instead.
- Do NOT run the full system test suite — only run individual test files
- Check `logs/error.log` when debugging failures
