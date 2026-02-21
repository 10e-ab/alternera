# PRD: Wire TLS Certificate Verification Into All Outbound Connection Paths

## Introduction

The `CertificateVerifier` infrastructure for per-tenant TLS certificate verification is fully built — including the verifier module, hostname skip list, custom CA certificate management, and a complete UI in the tenant settings page. However, not all outbound connection paths actually use it. The WebSocket handler hardcodes `verify: :verify_none`, and fallback clauses in pools silently degrade to `verify_none` when tenant context is missing. This feature closes that gap so the infrastructure is consistently applied everywhere.

## Goals

- Wire `CertificateVerifier` into the WebSocket handler so WebSocket upstream connections respect per-tenant TLS settings
- Ensure fallback paths (missing tenant_id/hostname) return 502 instead of silently degrading to `verify_none`
- Achieve 100% consistency: every outbound HTTPS connection uses `CertificateVerifier` when tenant context is available
- Tenants opt-in via the existing UI — no forced migration of existing tenants (they remain on their current `ssl_verification_mode` setting)

## Current State

### Already wired (using CertificateVerifier):
- `mint_http1_pool.ex` — HTTP/1.1 pool (line ~615, with `verify_none` error fallback at line 633)
- `mint_http2_pool.ex` — HTTP/2 pool (line ~1810, with `verify_none` error fallback at line 1832)
- `protocol_cache.ex` — Protocol detection probes (line ~293, with `verify_none` error fallback at line 302)

### NOT wired (hardcoded `verify_none`):
- `websocket_handler.ex:225` — WebSocket upstream connections. No tenant context passed at all.

### Correct as-is (server-side SSL, not outbound):
- `http_proxy_server.ex:2162` and `:2408` — MITM proxy accepting client connections with its own cert. `verify_none` on the server side is correct (we don't verify client certs).

### Existing UI (already complete):
- `SslVerificationTab` in tenant settings: verification mode toggle (verify_peer / verify_peer_custom_ca / verify_none), hostname skip list management, CA certificate upload (PEM paste), certificate extraction from live hosts, certificate viewing/download/delete.

## User Stories

### US-001: Wire CertificateVerifier into WebSocket handler
**Description:** As a tenant admin, I want my TLS verification settings to apply to WebSocket upstream connections so that WebSocket traffic has the same security posture as HTTP traffic.

**Acceptance Criteria:**
- [ ] `websocket_handler.ex` `establish_connection/1` accepts tenant_id and hostname parameters
- [ ] SSL options are fetched from `CertificateVerifier.get_ssl_options(tenant_id, hostname)`
- [ ] Upstream WebSocket connections to HTTPS/WSS endpoints use tenant TLS settings
- [ ] When CertificateVerifier returns an error, the WebSocket upgrade fails with a clear error (not silent fallback)
- [ ] Callers of `upgrade_connection/4` pass tenant_id through

### US-002: Thread tenant context through WebSocket upgrade path
**Description:** As a developer, I need tenant_id available in the WebSocket handler so CertificateVerifier can look up per-tenant settings.

**Acceptance Criteria:**
- [ ] The call site in `http_proxy_server.ex` that invokes `WebSocketHandler.upgrade_connection` passes tenant_id
- [ ] tenant_id is threaded from the proxy request context through to `establish_connection`
- [ ] No changes needed to the WebSocket public API beyond accepting tenant_id

### US-003: Improve error handling for missing tenant context in pools
**Description:** As an operator, I want clear 502 errors when tenant context is missing for HTTPS connections instead of silent fallback to unverified connections.

**Acceptance Criteria:**
- [ ] Fallback `transport_opts(:https, _tenant_id, _hostname)` clauses in `mint_http1_pool.ex`, `mint_http2_pool.ex`, and `protocol_cache.ex` log a warning (already done) AND the log clearly indicates this is a security degradation
- [ ] When `CertificateVerifier.get_ssl_options/2` returns `{:error, _}`, the connection attempt returns 502 Bad Gateway to the client instead of proceeding with `verify_none`
- [ ] Error message in 502 response indicates certificate verification failed (e.g., "TLS certificate verification failed for upstream host")

### US-004: Verify existing UI covers all settings
**Description:** As a tenant admin, I want to confirm the existing SSL Verification tab provides everything needed to manage TLS verification.

**Acceptance Criteria:**
- [ ] Verification mode toggle works (verify_peer, verify_peer_custom_ca, verify_none)
- [ ] Hostname skip list can be edited (newline-separated hostnames with wildcard support)
- [ ] CA certificates can be uploaded via PEM paste
- [ ] CA certificates can be extracted from a live host
- [ ] CA certificates can be viewed, downloaded, and deleted
- [ ] Settings changes take effect on new connections without proxy restart

### US-005: System test — WebSocket TLS verification
**Description:** As a developer, I want a system test (against a live proxy) confirming WebSocket upstream connections respect per-tenant TLS settings.

**Acceptance Criteria:**
- [ ] New file `system_test/websocket_tls_verification_test.exs` following existing system test patterns (bootstrap, ExUnit, SystemTestHelper)
- [ ] Test: WSS connection with `verify_peer` succeeds against a host with a valid CA-signed cert
- [ ] Test: WSS connection with `verify_peer` to a self-signed host fails (proxy returns error / connection refused)
- [ ] Test: WSS connection with `verify_none` to a self-signed host succeeds
- [ ] Test: WSS connection with `verify_peer` to a self-signed host succeeds when the host is in the hostname skip list
- [ ] Tests use `SystemTestHelper.update_tenant_ssl_skip_hosts` and tenant SSL mode update to toggle settings between tests
- [ ] Tests clean up SSL settings in `setup`/`on_exit` to avoid leaking state to other test files

### US-006: System test — HTTP/HTTPS TLS verification (verify existing pools)
**Description:** As a developer, I want system tests confirming HTTP/1.1 and HTTP/2 outbound connections respect per-tenant TLS settings, validating the existing CertificateVerifier wiring works end-to-end.

**Acceptance Criteria:**
- [ ] New file `system_test/tls_verification_test.exs` (or extend existing `ssl_certificate_test.exs`)
- [ ] Test: HTTPS request with `verify_peer` succeeds against a host with a valid cert (e.g., `https://httpbin.org/get` or similar public endpoint)
- [ ] Test: HTTPS request with `verify_peer` returns 502 when upstream cert is untrusted (self-signed / expired)
- [ ] Test: HTTPS request with `verify_none` succeeds regardless of upstream cert validity
- [ ] Test: HTTPS request with `verify_peer` succeeds for a self-signed host when that host is in the skip list
- [ ] Test: Verify `ssl_verification_mode` change via API takes effect on subsequent requests without proxy restart
- [ ] Tests cover both HTTP/1.1 and HTTP/2 outbound paths (use `outbound_protocol_preference` to force each)

### US-007: System test — 502 error response on verification failure
**Description:** As a developer, I want a system test confirming that TLS verification failures produce a clear 502 response, not a silent fallback.

**Acceptance Criteria:**
- [ ] Test: When tenant has `verify_peer` and upstream has an untrusted cert, proxy returns HTTP 502
- [ ] Test: The 502 response body contains a message indicating TLS/certificate verification failure
- [ ] Test: The certificate error is recorded in the `certificate_errors` table (queryable via Ash)
- [ ] Test: Error is visible in the SSL Errors tab of the proxy monitor (check via API or DB query)

## Functional Requirements

- FR-1: `WebSocketHandler.establish_connection/1` must accept tenant_id and use `CertificateVerifier.get_ssl_options/2` for SSL options when scheme is `:https`/`wss`
- FR-2: `WebSocketHandler.upgrade_connection/4` (or new arity) must accept and pass tenant_id through to `establish_connection`
- FR-3: When `CertificateVerifier.get_ssl_options/2` returns `{:error, _}`, the proxy must return HTTP 502 Bad Gateway with body "TLS certificate verification failed for upstream host"
- FR-4: Fallback `transport_opts` clauses (no tenant context) must log at `:warning` level with message identifying the security degradation
- FR-5: All changes must be backward-compatible — existing callers that don't pass tenant_id should continue to work (with the current `verify_none` fallback behavior and a warning log)
- FR-6: The existing `SslVerificationTab` UI requires no changes (it already covers all needed functionality)

## Non-Goals

- No forced migration of existing tenants to `verify_peer` — tenants opt-in via UI
- No changes to server-side SSL in `http_proxy_server.ex` (MITM proxy cert handling)
- No changes to test clients, load test clients, or system test support files (they correctly use `verify_none` as test infrastructure)
- No changes to `tls_config.ex`, `debug_helper.ex`, or `certificate_extractor.ex` (utility/debug tools, not proxy data path)
- No new UI work — the SSL Verification tab already exists with full functionality
- No changes to the `CertificateVerifier` module itself — it's already complete

## Technical Considerations

- **WebSocket handler signature change**: `upgrade_connection/4` needs tenant_id. Consider adding it as a 5th argument or passing it in an opts keyword list to avoid breaking the existing 4-arity call
- **Connection pooling**: HTTP/1 and HTTP/2 pools already have tenant_id in their state. WebSocket handler is the only one that doesn't
- **Settings caching**: `CertificateVerifier` uses `Settings.get_settings/1` which reads from ETS cache — no DB round-trip per connection
- **Hot reload**: SSL settings changes propagate via ETS cache update (no restart needed). New connections pick up changes immediately; existing connections are unaffected
- **Incremental rollout**: Wire one pool at a time (WebSocket first since it's the only unfinished one), verify with tests between each change

## Success Metrics

- Zero outbound HTTPS connections use hardcoded `verify: :verify_none` in production code paths (excluding test infrastructure and error fallbacks)
- WebSocket WSS connections respect per-tenant TLS verification settings
- All existing unit tests, integration tests, and system tests continue to pass
- New system tests pass for: WebSocket TLS verification, HTTP/HTTPS TLS verification (both HTTP/1.1 and HTTP/2), and 502 error response on verification failure
- System tests validate end-to-end behavior against a live proxy — not just unit-level mocks

## Open Questions

- Should the 502 behavior on CertificateVerifier error be configurable per-tenant (strict mode vs. permissive fallback), or is hard 502 always correct?
- Should we add a "test connection" button in the UI that lets a tenant verify their TLS settings work against a specific upstream before committing the change?
