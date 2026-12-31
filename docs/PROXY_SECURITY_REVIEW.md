# Proxy Security Review

**Date:** 2026-10-03
**Scope:** the data plane — forward proxy (:8888), reverse proxy (:8443 / :8080),
TLS and certificate handling, HTTP/1.1 and HTTP/2 codecs, WebSocket, interception
(rules, mocks, spies) and recording. The web application was covered by
`docs/SECURITY_AUDIT.md` and is touched here only where the data plane reaches it.
**Commit reviewed:** `a900935ee` (`main`). `file:line` references are as of that
commit and will drift; treat them as pointers to the function, not the line.

> **Status of this document:** a dated record of one review. Nothing here was
> exercised against a running proxy: the findings are code traces, and memory,
> rate and ratio figures are estimates. Each finding says how far it was
> verified. REV-1 to REV-9, FWD-1 to FWD-7, TLS-1 to TLS-7, H1-1 to H1-8, REC-1, INT-1,
> H2-1 to H2-10 and INT-3 to INT-10 are fixed (see Remediation status, which also
> names what each fix leaves); INT-11 is fixed in part, with one item open.

## Remediation status

| ID | Status | Fix |
|---|---|---|
| REV-1 | **FIXED** | `H1PoolForwarder` takes the h2c upgrade branch only on a connection with no reverse context; the reverse door ignores the offer and forwards the request as HTTP/1.1. Pinned by `test/integration/reverse_proxy_h1_test.exs`. |
| REV-2 | **FIXED, with a residual** | The reverse trust follows the dial target, not the connection. `H1PoolForwarder.reverse_trusted?/2` holds only when the request dials the site's fixed upstream host and port, so a target that a `rewrite_host` or `rewrite_url` rule chose goes through the client-SSRF guard and into the pool under an untrusted key. `H2HolderCodec.reverse_trusted?/3` does the same on HTTP/2, where a rule rewrite now moves the dial as it does on HTTP/1.1 (`upstream_target/3`; before, HTTP/2 dialed the fixed upstream whatever a rule rewrote). Pinned by `test/integration/reverse_proxy_h1_test.exs` and `test/integration/reverse_proxy_h2_test.exs`. WebSocket needed no change: a handshake runs through the rules, but `WebSocketUpgrade.reverse_dial_override/1` pins its dial to the fixed upstream whatever a rule rewrote. The site's own upstream is checked as well, at save and at dial. `SsrfProtection.resolve_reverse_upstream/3` is what `H1Connection`, `H2Connector` and `WebSocketUpgrade` send a reverse-trusted target through: a host that is not on the installation's allowlist (`SSRF_CONNECT_ALLOWLIST`) gets the whole forward check, so loopback, private and reserved upstreams are refused; an allowlisted host is still looked up, is dialed at the addresses that were looked up, and is refused when one of them is link-local or a metadata address (`169.254.0.0/16`, `fe80::/10`, `fd00:ec2::254`). `ReverseSite.Validations.UpstreamHostAllowed` applies the same rule to an upstream written as an address when a site is created or its `upstream_host` is changed. Pinned by `test/alternera/proxy/ssrf_protection_test.exs`, `test/alternera/proxy/reverse_site_upstream_host_test.exs`, `test/integration/reverse_proxy_h1_test.exs` and `test/integration/reverse_proxy_ws_test.exs`. **Behaviour change, needs a migration note:** an installation that fronts a service on the proxy's own host or on a private network has to list those upstream hosts in `SSRF_CONNECT_ALLOWLIST`, written as the sites have them; until then such a site answers 502. A stored site is not re-validated until its `upstream_host` is edited. **Residual:** `SelfLoopGuard` is still a literal string match, so with loopback allowlisted a name that resolves to loopback on the proxy's own forward port is not caught by it; the node's own non-loopback address is not on any deny list. **2026-12-16 (security review F14):** a site whose upstream is the node itself under such a name or address no longer recurses until pools and timeouts run out: the reverse door writes `Alternera-Hops` (the count received plus one) on every request to a site's upstream and answers 508 to a request that arrives with 8 or more (`Proxy.Hops`), at both doors and on the WebSocket handshake. Pinned by `test/alternera/proxy/hops_test.exs`, `test/integration/reverse_proxy_h1_test.exs` and `reverse_proxy_h2_test.exs`. **2026-11-30:** that listing no longer opens the host to the forward door. An entry is `host[:port][@forward|@reverse|@both]` and answers for a reverse site's upstream alone unless it names a door (`SsrfAllowlist.allows?/4`); before, one list served both doors on every port, so the `127.0.0.1` this note asks for let every client `CONNECT` to every port of the proxy's host. A forward target an entry allows is now looked up and dialed at those addresses as well, and a link-local or metadata answer refuses it. An installation whose suites or clients reach loopback through the forward door has to write those entries with `@both`. |
| REV-4 | **FIXED** | The reverse door serves a request target only in origin-form, as `*`, or as absolute-form with a lower-case `http://` or `https://` scheme (`H1Grammar.served_request_target?/1`); anything else is 400, at the ingress for the first request and in `H1PoolForwarder.route_check/2` for later ones. Pinned by `test/integration/reverse_proxy_h1_test.exs` and `test/alternera/proxy/streaming/h1_grammar_test.exs`. The failing test settled the "suspected" part on the proxy side: `GET ws://other.example/x` with the site's `Host` was forwarded and answered 200. This also closes H1-7 on the reverse door; the forward door is unchanged. Not run: the http11probe and http-garden reverse suites. |
| REV-5 | **FIXED, with residuals** | `H1PoolForwarder` gives every request head one deadline of 30 seconds from its first byte (`keep_reading_head/3`), the one the ingress gives a connection's first head, and answers 408 when it passes; before, each byte restarted the read timeout. It applies to the keep-alive heads of both doors. Pinned by `test/alternera/proxy/streaming/h1_pool_forwarder_test.exs`. A site also has a connection cap of its own: `ReverseSite.max_concurrent_connections` (empty means none), which `Ingress.claim_slots/1` claims after the tenant's quota (`ConnectionAdmission.claim_site_slot/3`). A connection over it gets 503, or `GOAWAY(ENHANCE_YOUR_CALM)` on HTTP/2, and gives its tenant slot back at once. A cap below the tenant's quota is what leaves the tenant's forward-clients room when anonymous clients fill a site. The count is per node and a slot comes back when the connection's process ends. Pinned by `test/contract/proxy/connection_admission_site_cap_test.exs`, `test/integration/reverse_proxy_gating_test.exs` and `test/alternera/proxy/reverse_site_connection_cap_test.exs`. Migration `20261004155402_add_reverse_site_max_concurrent_connections`; two ETS tables are created at boot, so a running node needs a restart. **Residuals:** the cap is unset by default, so a site is bounded by the tenant's quota alone until someone sets it; there is no request-rate limit on the door; a connection that sends nothing between requests still holds its slot for the tenant's read timeout. A site that has a connection cap shows it under its hostnames in the site list. |
| REV-6 | **FIXED** | On a site with `forward_headers` on, the upstream gets exactly one `X-Forwarded-For`, one `X-Forwarded-Proto` and one `X-Forwarded-Host`, each the proxy's own, on HTTP/1.1, on the WebSocket handshake and on HTTP/2: the first line a client sent under a name takes the proxy's value and later ones are dropped (`reverse_replace_or_append/4`, `reverse_set_xff/2`; `inject_reverse_forwarded_headers/4` on HTTP/2). The H1→H2 bridge, an HTTP/1.1 client's request to an HTTP/2 upstream, was missed by that fix and sent the client's own copies on: it now drops them and adds the proxy's three (`reverse_forwarded_header_list/4`), pinned by the bridge test in `reverse_proxy_h1_test.exs`. The client's `X-Forwarded-For` chain is replaced by the connection's peer address, not appended to, and a client's `Forwarded` and `X-Real-IP` are dropped. Pinned by `test/integration/reverse_proxy_h1_test.exs`, `reverse_proxy_ws_test.exs` and `reverse_proxy_h2_test.exs`. Decided, and left as it is: a site with `forward_headers` off adds nothing and strips nothing, which is how a site behind another proxy keeps that proxy's chain (the reverse door has no notion of a trusted hop); other headers an origin might read a client address from (`X-Client-IP` and the like) pass. **Behaviour change:** an upstream that read the client's own `X-Forwarded-For` entries no longer sees them, and a rule cannot set any of the five names on a site with `forward_headers` on (the forwarded headers are written after the rules). **Extended (2026-12-25):** with `forward_headers` on, the client's other `X-Forwarded-*` headers, `X-Original-URL`, `X-Original-Host` and `X-Rewrite-URL` are dropped before the pipelines, so a step may set one (`ReverseHeaders.client_forwarding?/1`); and on every site a `_` or `.` twin is dropped when its `-` form is in the outgoing head or is `Content-Length` or `Transfer-Encoding` (`ReverseHeaders.shadowing_twins/1`). A twin whose `-` form is absent still passes. |
| REV-7 | **FIXED, with residuals** | `HostnameSyntax` refuses four kinds of claim beyond bad syntax: a wildcard with fewer than two labels after `*.` (so `*.com` is refused and `*.co.uk` is not: there is no public-suffix list); an address, meaning a name whose last label is a number (`192.0.2.1`, `127.1`); the hostname the application itself is served on (the endpoint's `url: [host: ...]`, from `PHX_HOST`); and a wildcard that covers that hostname. The last two because cookies are scoped by host and not by port, so a site under that name on the reverse listeners would be sent the dashboard's session cookies. A site can claim at most 50 hostnames (`Validations.HostnameCount`). Pinned by `test/alternera/proxy/reverse_site_hostname_limits_test.exs`. **Residuals:** single labels still pass (decided: internal names are common); there is no operator-defined reserved list beyond the application's own hostname; a hostname stored before a rule existed stays until its site's hostnames are next saved. Narrowed after the first live conformance run: a build served on `localhost` because it was given no `PHX_HOST` (development and test; a release falls back to `example.com`) reserves nothing, because the conformance suites register that name for their sites; with it reserved, `h2spec-reverse` could not create its fixture site on a development server. An installation whose `PHX_HOST` is set to `localhost` reserves it like any other hostname. |
| REV-8 | **FIXED** | A reverse connection is tagged with its site where the ingress admits it (`ConnectionTracker.tag_current_site/1`), and every reload of the vhost table ends the connections of sites that are no longer in it (`SiteCache.close_unserved_connections/1`, `ConnectionTracker.close_sites_not_in/2`): `GOAWAY` on HTTP/2, Close(1001) on a WebSocket, the socket shut down on HTTP/1.1, a kill after five seconds. That covers a disabled or deleted site, the tenant's reverse switch, and the installation flag going off; it reaches the node that made the write before the write returns and the others within the 30-second refresh. The reload no longer empties the table before refilling it, which this needed: a lookup, or the close, during that window would have seen no sites. Pinned by `test/alternera/proxy/connection_tracker_test.exs`, `test/integration/reverse_site_disable_live_connections_test.exs` and `test/integration/reverse_proxy_ws_test.exs`. Unchanged: a site that stays served keeps its open connections on the upstream and header settings they resolved, so an edit applies to new connections only. A third ETS table is created at boot (`:proxy_connection_sites`), so a running node needs a restart. |
| REV-3 | **FIXED** | `H1PoolForwarder.route_check/2` holds every request of a reverse connection to the route the ingress gave the first: `CONNECT` is 405, an absent `Host` is 400, and a `Host` or an absolute-form authority that does not resolve to the pinned site in `SiteCache` is 421, answered before rules, mocks or the upstream see the request, counted as a front-door refusal of the pinned site's tenant, and the connection is closed. Pinned by `test/integration/reverse_proxy_h1_test.exs`. The check reads the live table, so it also covers the HTTP/1.1 half of REV-8: a site disabled or deleted while a connection is open is refused at that connection's next request. An idle connection, and one a WebSocket relay has taken over, stay open. |
| FWD-1 | **FIXED, with residuals** | `Authenticator.authenticate/2` evaluates a presented `Proxy-Authorization` before the source address. The credential names the user; the address counts only when it is that user's own; a credential from another user's address is served as the credential's user under that user's policy; a header that does not verify is refused and the address does not stand in for it. `HttpProxyServer.authenticate_for_streaming/2` no longer authenticates a partial head by address, since the credential may be in the unread bytes. Pinned by `test/unit/proxy/authenticator_test.exs` and `test/alternera/proxy/http_proxy_server_legacy_dispatch_test.exs`. **Residuals:** (1) an h2c prior-knowledge connection from a registered address, on the plain port or the TLS leg, is still authenticated by address before its first `HEADERS` is read; closing that sends every address-authenticated h2c connection through the first-`HEADERS` peek, which wants an h2spec-forward run. (2) A request that carries no credential is attributed by address as before. A client that sends its credential only after a 407 challenge, which is what browsers and most HTTP libraries do, never gets the challenge from an address another tenant has claimed: its first request is served as that tenant's user. The fix therefore protects clients that send the credential with the first request (`curl --client`, the relay) and no others. What bounds it is who may claim an address: the `:create` policy of `ProxyIpAddress` admits the licensed super admin and the system actor, and a `tenant_admin` or `developer` only where `Policies.SingleTenantInstallation` holds (the `multi_tenant` feature is off and at most one tenant exists; an unlicensed installation has no working super admin, and no second tenant to take an address from). Reading, switching off and deleting an address stay with the tenant's admins, and the tab leaves the inputs out for a user who may not claim. Pinned by `test/alternera/accounts/proxy_ip_address_claim_policy_test.exs` and `test/alternera_web/live/tenant_show/clients_tab_ip_claim_test.exs`. Still true: nothing checks that the super admin's tenant controls the address. **Behaviour change:** on an installation with more than one tenant a tenant admin can no longer add a source address. a client on a registered address that sends a `Proxy-Authorization` which does not verify used to be served by address and now gets 407. |
| FWD-2 | **FIXED** | `SsrfProtection.resolve_connection/3` replaces `validate_connection/3`: it looks the name up once, checks every answer and returns the IPv4 addresses it checked, and `Connect.dial_passthrough/3`, `H1Connection`, `H2Connector`, `WebSocketUpgrade` and direct replay connect to those addresses (`SsrfProtection.connect_tcp/4`, `dial/3`), keeping the name for SNI, certificate verification and `Host`. The guard has no entry point that only answers yes or no. The hardening is in: 6to4 and Teredo addresses are checked as the IPv4 address they carry, and `64:ff9b:1::/48` is refused. Pinned by `test/alternera/proxy/ssrf_protection_test.exs`; `websocket_upgrade_test.exs` and `replay_executor_direct_test.exs` cover the two dials whose shape changed. Not changed: an allowlisted host is still not looked up by the guard and is dialed by name, and a reverse site's upstream is still not checked at all (REV-2). The dial sites cannot be made to see two different answers in a test, so what pins them is the API shape, not a reproduction. A consequence found by `http11probe-forward` after the push: reading the head to its end before authenticating put the oversized heads of address-authenticated clients in the dispatcher's read loop, which answered 431 for a request line that never ended where the forwarder answers 400 (`MAL-LONG-METHOD`). The loop now makes the same split (`HttpProxyServer.refuse_oversized_head/2`), pinned by `test/integration/plain_leg_oversized_head_test.exs`. |
| FWD-3 | **FIXED** | `HttpProxyServer.authenticate_for_streaming/2` and `tls_leg_require_password/6` ask `AuthRateLimiter.blocked?/1` before verifying a credential: a request that carries `Proxy-Authorization` from a blocked source is answered 429 with nothing verified. Pinned by `test/integration/forward_proxy_h1_auth_rate_limit_test.exs` and `test/integration/secure_ingress_cert_auth_test.exs`. A request with no credential is not gated on this path, so a client that authenticates by address alone is served while its address is blocked; `CONNECT` and h2c refuse every request from a blocked source. |
| FWD-4 | **FIXED** | The reader is its own module, `ProxyProtocol.read_header/1`. It gives up on a v1 line at the 107 bytes the protocol allows, and takes the source only when it parses strictly as an address of the family the line names (`TCP4`, `TCP6`), returning it in the form `:inet.ntoa/1` gives a socket's peer address. A line that is too long, ends wrongly or names no such address is not believed and the connection goes on under the socket's own address. Pinned by `test/alternera/proxy/proxy_protocol_test.exs`. Unchanged: each byte of the line still has its own one-second timeout, so a line can take up to 100 seconds to arrive; whether the header may be believed at all remains a deployment matter. |
| FWD-5 | **FIXED** | The first request head of a plain connection has one budget, `initial_request_timeout_ms` (30 s) from its first bytes (`HttpProxyServer.start_plain_head_deadline/0`), shared by the streaming dispatcher's retry loop (`read_more_request_head/2`, which closes the connection when it runs out) and by the parse front door a `CONNECT` takes (request line and header lines, answered 408); it is cleared once the head is complete. Before, every read got a fresh timeout. Pinned by `test/integration/plain_leg_head_deadline_test.exs`. Connections that have not authenticated are bounded as well, by a budget and not by a fixed cap per address (a fixed cap would hit every client behind one NAT, and a burst from one address would need tuning). `ConnectionAdmission` counts a connection as unauthenticated from its admission until it gets an identity (`mark_authenticated/1`, called where a tenant slot is claimed and where `ConnectionTracker.set_tenant/2` tags it). Such connections may fill half of `max_total_connections`. Below that nothing changes. At it, an address is admitted only while it holds less than its share, the budget divided by the addresses holding unauthenticated connections, so five addresses that filled the budget are each held to a fifth while a sixth is let in; an address registered for a client is not held back. Pinned by `test/contract/proxy/connection_admission_unauthenticated_budget_test.exs` and `test/integration/forward_proxy_h2c_auth_test.exs`. Found on the way and fixed with it: a connection authenticated from its first HTTP/2 `HEADERS` was never tagged with its tenant, so it would have stayed counted, and disabling the tenant did not close it (`Http2Handler.admit_authenticated_h2c/5` now tags it). Two more ETS tables at boot. Left: nothing is taken back from an address over its share, its connections end at the head deadline; the half is a constant, not a setting. Not run: the load tests, whose cold bursts come from one registered address. |
| FWD-6 | **FIXED** | `Authenticator.verify_from_database/2` spends one Bcrypt verification on every refused password: `Bcrypt.no_user_verify/0` for a username nobody has, for a user who does not authenticate by password and for a lookup the database could not answer (which is now logged as an error). Pinned by `test/unit/proxy/authenticator_unknown_user_cost_test.exs`, which watches for the call rather than timing it. |
| FWD-7 | **FIXED** | `ProxyIpAddress` create runs `Accounts.Validations.ClientInTenant`: the client is read without authorization and the row is refused, with an error on `client_id`, unless the user's tenant is the row's; an unknown user gets the same error. The update action accepts neither field. Pinned by `test/alternera/accounts/proxy_ip_address_tenant_match_test.exs`. The failing test settled the "suspected": with the system actor the mixed row was created. Rows stored before the check are not re-validated. |
| INT-6 | **FIXED**, one item left | `RulesCompiler.record_execution_option/1` reads `compiler_options["record_execution"]` as a boolean and the generated module gets that literal; nothing else of the option reaches the source. The same change fixes the functional bug: an atom-keyed `record_execution: false`, which is what the rules page sends, used to compile as `true`. Pinned by `test/alternera/routing_rules/rules_compiler_options_test.exs`. Left: `TestController.exchange_json` still returns headers and bodies unmasked to a key of any role. |
| INT-7 | **FIXED, with residuals** | (a) Done: a test execution of a request marked `redact_credentials` stores nothing taken from the request body, a credential header or the response body. `TestExecutionRecorder` passes every row and broadcast through `Testing.ExecutionRedaction`, an allow-list that keeps the test's own fields and replaces the rest, `matched_conditions[].actual` included; the failure log and the failure-reason response header are value-free as well. Pinned by `test/alternera/testing/test_executor_credential_redaction_test.exs`. Left in (a): the assertion modules' own error logs (a schema-validation exception in `response_body_assertion.ex` logs the JSON it was given), and the mocked-CONNECT island passes no `auth_info` to the executor. (b) Done: re-authorising a replay needs `developer` or above (`TestWriteAccess`); the modal leaves the option out and off for anyone else, and a send that asks for it without the role is refused and logged. Pinned by `test/alternera_web/components/replay_modal_reauthorize_access_test.exs`. The other ways to spend a profile's credentials take the same role: running a probe or a scenario by hand (`run_probe` in `TestsLive` and `TestsListTab`, `run_scenario` in `ScenariosTab`), the tab's **Fetch token now** and the MCP `fetch_auth_profile_token` tool. Each asks at event time, refuses and logs a crafted event, and the pages leave the control out for anyone else; scheduled runs and the webhook are unchanged, and the MCP `run_scenario` tool already needed the role. Pinned by `test/alternera_web/live/tests/manual_run_access_test.exs`, `test/alternera_web/live/authorization_tab_fetch_access_test.exs` and `test/alternera/mcp/auth_profile_tools_test.exs`. Not done in (b): the injected `Authorization` is still recorded as the tenant's masking leaves it. (c) Done: a profile's token goes only to `https` and only to one port. `AuthProfile` has `port` (empty means the scheme's default) and `allow_http` (off by default), and `AuthHostMatcher.match_url/2`, which replaced the hostname-only `match/2`, considers a profile only when the URL's scheme is `https`, or `http` with `allow_http`, and its effective port is the profile's; the test runs before the most specific profile is picked, so an exact-host profile on the wrong port does not shadow a wildcard that applies. Both callers, `ProbeExecutor` and the replay modal, pass the URL. Pinned by `test/alternera/testing/auth_host_matcher_scheme_port_test.exs` and `probe_executor_host_auth_scheme_test.exs`. Migration `20261004103351_add_auth_profile_port_and_allow_http`, no backfill. **Behaviour change:** an existing profile now applies to `https://host/` on port 443 only; one that was used over `http://` or against another port stops injecting, and the request goes out without `Authorization`, until its port is set or plain http is allowed. A `log_viewer` can no longer run a probe or a scenario by hand or force a token fetch. Left: the profile's own `token_url` is not held to `https`; the MCP `update_auth_profile` tool cannot clear a port once set (it drops nil arguments; the form can). |
| INT-8 | **FIXED** | `Archive.extract_archive/1` reads the archive's directory with `:zip.table/1` and refuses more than 10,000 entries or more than 100 MB of declared size before anything is inflated, then inflates each entry itself (`:zlib.safeInflate/2`) with the entry's declared size as the ceiling and checks its CRC-32; an encrypted entry, or a method other than stored or deflate, refuses the archive. `Importer` treats input that starts with a ZIP signature as an archive and nothing else, so a refused archive is reported with its reason and is no longer handed to the YAML parser. Pinned by `test/alternera/export_import/archive_test.exs` and `importer_test.exs`. The failing tests showed both halves: an entry declared as 10 bytes inflated to 1 MiB and was accepted, and an archive refused for its entry count came back as "malformed yaml". The suspected YAML alias expansion is not real: `YamlElixir` does not expand an alias into its anchor's structure (it yields the wrong scalar instead, which is a correctness quirk, not an amplification). What the review did not list is the YAML parser itself: measured, it holds 33 to 45 times the document's size in memory and takes about 0.3 s per MiB, so a 50 MB YAML file from the import page, or one 100 MB YAML entry of an archive, cost gigabytes. That is bounded as well: `Importer` refuses a YAML file over 10 MB without parsing it, and `Archive` refuses an archive whose `meta.yaml`, `settings.yaml`, `rules/` or `tests/` entry is declared over 1 MB. Pinned by the same two test files. **Behaviour change:** a single-file export whose inline bodies take it past 10 MB can no longer be imported; it has to travel as an archive, where a body over 64 KB is a file of its own. A 10 MB YAML file still costs about 400 MB and 3 s to parse, and several at once add up. |
| INT-9 | **FIXED** | `H1PoolForwarder.rule_request_to_h1_parsed/2` drops a framing header a rule wrote in any case other than lower case before the existing check runs, so `Content-Length` and `Transfer-Encoding` are pinned to the client's whatever the rule's author typed; sends a rule-added header only if its name is a token; and uses a rewritten method only if it is a token and a rewritten target only if it carries no space and no control octet, keeping the client's otherwise. `ValidateTransformations` refuses, when a rule is saved, a header name that is not a token and a path with a space or a control character. Pinned by `test/alternera/proxy/streaming/h1_pool_forwarder_rule_request_shape_test.exs` and `test/alternera/routing_rules/routing_rule_transformations_test.exs`. The failing tests showed the upstream receiving `content-length: 5` next to `Content-Length: 0`, `Content-Length : 7`, and `GET /a b HTTP/1.1`. HTTP/2 was already covered for the target, the method, `transfer-encoding` and CR, LF, NUL or a colon in a name: the rewritten request passes `HeaderTranslator.validate_request/1`, which resets the stream. That validator now holds every field name to the token grammar as well (H2-7), so a rule stored before the save-time check, with a space in a header name, resets its stream instead of reaching an HTTP/1.1 upstream through the bridge. An `add` of a header that exists in another case still sends both (documented behaviour; for `Host` that is two `Host` lines). **Behaviour change:** a rule whose header name is not a token, or whose path has a space, can no longer be saved, and one already stored is applied without that header or that path. |
| INT-10 | **FIXED** | `RegexCache` gained `match_compiled?/2`, `run_compiled/2` and `replace/3`, which run a compiled regex under the cache's limit of 100,000 steps and report a match that ran past it. Every tenant-authored pattern goes through them or through `match?/2`: test conditions (`ConditionEvaluator`), rule host, URL and path patterns including the wildcard ones (`RoutingRuleMatcher`), `regex_replace` transformations (`RoutingRules.Transformer`), the three regex assertions, `IgnoreRuleMatcher`, `SimilarityMatcher`, and the regex host check in a compiled rule module. A match past the limit counts as no match and is logged; a `regex_replace` leaves its value unchanged. `BodyPatterns` fails closed: `substitute/4` returns the token in place of the whole body, `remove/3` returns `""` and `any_match?/3` answers true. Pinned by `test/alternera/regex_cache_limit_test.exs`, `body_patterns_limit_test.exs`, `testing/regex_condition_limit_test.exs`, and by `regex_call_sites_test.exs`, which fails on a `Regex` call in `lib/` whose pattern is neither a literal nor a module attribute. The runtime test settled the suspected part: under the VM's default limit one attempt of a backtracking pattern took 118 ms, and `Regex.replace/3` returned the body unchanged, so a mask or redaction pattern that did not finish stored and showed the body as it was. Left: a rule module compiled before this keeps `Regex.match?/2` in its host check until the tenant compiles again; `RegexCache.match?/2` compiles its pattern on every call; and masked search applies the body patterns in Postgres, whose regex engine has its own cost model and is not covered here. **Behaviour change:** a body on which a mask or redaction pattern does not finish is shown as the mask value, or stored as `[REDACTED]`, whole. |
| TLS-1 | **FIXED** | Both forward legs refuse a `CONNECT` host outside `H1Grammar.connect_host?/1` with 400; `CertificateManager` applies the same grammar, is a child of the application supervisor, no longer owns its cache table, and returns an exception while minting to the caller. Pinned by `test/integration/connect_authority_grammar_test.exs`, `test/unit/ssl/certificate_manager_test.exs` and `test/alternera/ssl/certificate_manager_supervision_test.exs`. The failing test reproduced the crash (`UnicodeConversionError` in the manager) before the fix. |
| TLS-2 | **FIXED** | Every `openssl` run in `CertificateManager`, `CertificateHelper` and `LeafCertificateMinter` goes through `SSL.OpenSSL.cmd/2`, which kills the program at a deadline (15 s; 60 s for generating a CA) and returns `:timeout` as the status. The two signing calls pass `-passin pass:`, so a passphrase-protected CA key is a failed read, not a prompt, and the mint fails at once with `{:generation_failed, _}`. `SSL.CaUploadValidation` checks an upload on the Certificates tab before it is stored: the certificate carries `CA:TRUE`; the key, when given, is not encrypted, is RSA or EC, and is the certificate's own. Pinned by `test/alternera/ssl/openssl_test.exs`, `ca_upload_validation_test.exs`, `leaf_certificate_minter_test.exs`, `test/unit/ssl/certificate_manager_test.exs` and `test/alternera_web/live/tenant_show/certificates_tab_upload_test.exs`. The runtime test settled the suspected part: `openssl x509 -req -CAkey` with an encrypted key prints "Enter pass phrase" and waits, and the manager test ran into its 30 s call timeout before the fix. Left: the check lives in the tab, which is the only route that uploads a CA; `TenantCertificate`'s `:create` and `:update` receive the key already encrypted and check nothing, so a new route has to call it. A CA stored earlier with such a key now fails every mint promptly, but nothing flags the row. The manager still signs inside its one process, so an `openssl` that is slow for another reason holds it up to the deadline (minting outside the singleton is TLS-3). The uploaded CA's key usage and expiry are not checked. |
| TLS-3 | **FIXED**, two items left | Four changes in `CertificateManager`. (1) The hostname is lower-cased and loses a trailing dot before anything else, so the spellings of one name are one leaf. (2) The cache is keyed by the leaf's name, not the hostname: every host a wildcard leaf covers is one row, and the table holds no more rows than there are leaves. (3) The manager no longer mints. It queues the job in `SSL.MintQueue` and a monitored process runs it: one mint per tenant at a time, at most 4 tenants at once, and a tenant whose mint ends goes to the back of the line, so another tenant's first request waits for a free slot and never for the backlog. Nothing is refused; a job whose caller has gone is skipped. This stands in for the rate limit the review asked for: a tenant's minting is serial, as before, and it is the tenant's own requests that wait. (4) A CA keeps at most 5,000 leaves; past that the oldest are removed, 500 at a time, with their cache rows, and a removed leaf is minted again on demand. Pinned by `test/unit/ssl/certificate_manager_test.exs` and `test/alternera/ssl/mint_queue_test.exs`. The failing test for (3) held one tenant's `openssl` on a named pipe: the other tenant's request came back only when the first one's deadline ran out. **Left:** the leaf is still minted before any dial, so a `CONNECT` to a name that does not resolve still costs a mint; and one tenant with many clients can still keep its own minting busy, which delays that tenant's own first-time hosts. The numbers (4 tenants, 5,000 leaves) are constants, not settings. Not run: the load tests, whose cold-`CONNECT` bursts go through this path. |
| H1-5 | **FIXED, with a residual** | The gate's cap stays node-wide, because the OTP supervisor it protects is, and its slots are divided per tenant while tenants compete: a slot row carries its holder's tenant, a waiting caller stamps its tenant on every retry, and a caller takes a free slot only while no other tenant is waiting or its own tenant holds no more than the cap divided by the tenants that hold or want slots (`H1Connection.within_tenant_share?/3`). A tenant alone still gets all 48. Pinned by `test/alternera/proxy/streaming/h1_connection_gate_test.exs`. **Residual:** a handshake in flight is not taken back, so the first dial of a tenant that arrives while another holds every slot still waits until one ends, up to that tenant's connect timeout. The impact was never measured ("suspected"), and no load test has run with the share in place. |
| H1-6 | **FIXED**, as an option | A tenant can have a WebSocket session closed when its recording stops: `websocket_close_on_recording_stop` (off by default, in the recording settings). `WebSocketUpgrade` passes it to `WebSocketRelay`; when a direction's recorder gives up (`WebSocketFrameRecorder.stopped?/1`: a frame it cannot parse or represent: a wrong mask bit, a 64-bit length with its top bit set, a control frame over 125 bytes or fragmented, a reserved opcode, a continuation with no message open; or inflated output past its ceiling) that direction ends, both sockets are closed and the session's close reason is `recording_stopped`. The chunk that stopped the recorder has already been relayed, and no Close frame is written (the relay cannot insert one between relayed bytes), so each peer sees the connection end. Pinned by `test/alternera/proxy/streaming/websocket_relay_test.exs` and `test/alternera/accounts/tenant_websocket_close_on_recording_stop_test.exs`. Migration `20261004155610_add_tenant_websocket_close_on_recording_stop`. Off, the behaviour is as described in the finding: the session continues unrecorded and its row names the reason. |
| TLS-4 | **FIXED** | `Connect` refuses an internal client's `CONNECT` with a 502, dialing nothing, when no leaf can be produced for the host (`refuse_internal_tunnel/5`), where an ordinary client's falls back to a blind tunnel; and when an internal client's handshake with the forged leaf fails, the connection is closed instead of being handed to `fallback_to_tunnel/6`. Pinned by `test/alternera/proxy/connect_internal_no_blind_tunnel_test.exs`. The TLS leg is unchanged: no internal client connects there. **Behaviour change:** on a tenant with no active CA, a probe, a token fetch or a replay through the proxy to an HTTPS host fails with that 502 instead of reaching the upstream. |
| TLS-5 | **FIXED** | A trusted certificate that is the peer's own is accepted only for a host it is trusted for (`CertificateVerifier.peer_anchor_allowed?/2`, asked from both places OTP ends validation without a hostname check: `partial_chain_anchor/3` when the match is the last certificate of the path, and the `selfsigned_peer` event). It is trusted for the host in its new `pinned_host`, which the two extract actions, Import Certificate and the MCP tool set, and for any host its own names cover; a tenant with hostname verification off is unaffected. A CA above the peer is an anchor as before, and the path under it gets OTP's hostname check. The migration fills `pinned_host` for rows the UI saved earlier, recognised by the description and name it wrote. Pinned by `test/alternera/ssl/certificate_verifier_pinned_leaf_test.exs` and `test/alternera/ssl/upstream_ca_certificate_pinned_host_test.exs`. Not done: uploaded anchors are still not checked for `CA:TRUE`. **Behaviour change:** a leaf that was uploaded by hand, or extracted and then given another description, has no pinned host after the migration and is accepted only where its names match; it has to be extracted again for the host. |
| TLS-6 | **FIXED** | `CertificateExtractor.extract_from_host/3` refuses one of the proxy's own listeners (`SelfLoopGuard`) and passes `SsrfProtection.resolve_connection/3` before it dials, and it dials the addresses that were checked; a refusal is answered "Destination not permitted". Pinned by `test/alternera/ssl/certificate_extractor_ssrf_test.exs`. Both LiveView callers (`ssl_verification_tab.ex`, `proxy_monitor/ssl_errors_tab.ex`) ask `PipelineWriteAccess.check/2` before anything is dialed, so extracting needs `tenant_admin`, the role that saves the result, and neither offers the action to anyone else. Pinned by `test/alternera_web/live/tenant_show/ssl_verification_extract_test.exs` and `test/alternera_web/live/proxy_monitor/ssl_errors_extract_access_test.exs`. Left as it is: the error text for a host the guard admits still distinguishes refused, timeout and TLS alert; with internal addresses refused, that text describes hosts a client can already probe through the proxy. |
| H1-7 | **FIXED** | Both doors now refuse, with 400, a request whose target is not origin-form, `*` or absolute-form with a lower-case `http://` or `https://` scheme (`H1Grammar.served_request_target?/1`, asked by `H1PoolForwarder.route_check/2`; the reverse door has done so since REV-4). The forwarder reads an authority from those two spellings only, so `HTTP://a/x`, `ws://a/x` and `a:80` were routed, matched and recorded by `Host` and sent to that origin as they stood. Pinned by `test/alternera/proxy/streaming/h1_pool_forwarder_test.exs`. The finding asked for case-insensitive schemes to be accepted; they are refused instead, as on the reverse door, which needs no second reading of the target anywhere. A `CONNECT` that reaches the forwarder is not judged by this check. Not run: the http11probe and http-garden forward suites. |
| H1-1 | **FIXED** | `H1Connection.confirm_drain/1` returns `:discard` whenever `recv_buffer` is not empty, in every framing mode. Pinned by `test/alternera/proxy/streaming/h1_connection_test.exs`. |
| H2-7 | **FIXED** | `HeaderTranslator.validate_request/1` and `validate_trailers/1` require every field name to be a lower-case token (`H1Grammar.token?/1`); a request or a trailer block with any other name is malformed and its stream is reset, on the direct HTTP/2 path and before the bridge writes an HTTP/1.1 head. Both response translators drop an upstream field whose name is not a token, as they already dropped one with CR, LF or NUL. Pinned by `test/alternera/proxy/streaming/bridge/header_translator_test.exs`. Not run: h2spec. |
| H2-8 | **FIXED** | `H2ConnectionHolder.select_from_capacities/2` treats a holder whose upstream advertises `MAX_CONCURRENT_STREAMS = 0` as full without dividing by it, so it is neither reused nor counted as headroom and the holder cap applies: at `http2_max_connections_per_host` the answer is `{:exhausted, true}`. The rescue in `pick_holder/2` no longer opens a connection past the cap either (`holders_at_cap?/2`). Pinned by `test/alternera/proxy/streaming/h2_connection_holder_test.exs`; the rescue path has no test, since nothing is known to raise there any more. |
| H2-9 | **FIXED** | `H2FrameRouter` caps a header block at 256 frames as well as at its byte size, so empty `CONTINUATION` frames, which add no bytes, no longer extend a block without end; over the cap the block is refused with the size cap's error and the connection gets its `GOAWAY`. Pinned by `test/alternera/proxy/streaming/h2_frame_router_test.exs`. An open header block also has a deadline: 30 seconds from its first frame, checked when a frame of the block arrives (`:header_block_timeout`, `GOAWAY(PROTOCOL_ERROR)`); a peer that then sends nothing is closed by the idle timeout. Pinned by the same test file, with the clock passed to `H2FrameRouter.feed/3`. Not run: h2spec. |
| H1-2 | **FIXED** | `H1Connection.recv_response_head/2` holds an upstream response head to the request side's rules before it is relayed: every field line has to pass `Http1Head.invalid_field_line?/1` (so a folded line, a line with no colon, whitespace before the colon and a control character in a value are refused), the status has to be exactly three digits, and a head with both `Transfer-Encoding` and `Content-Length` is refused instead of relayed with both. Each ends the exchange in a 502 and the upstream connection is discarded. Pinned by `test/alternera/proxy/streaming/h1_connection_test.exs`. **Behaviour change:** an origin that folds a response header, pads a field name, or sends both framing headers used to be relayed and now gets a 502; obs-text and empty values are still relayed. Not run: the http11probe and http-garden suites. |
| H1-3 | **FIXED** | `WebSocketMessageBuffer` holds its producers at a watermark, the design parked as §L4 of `docs/design/WS_RECORDER_DROP_RETHINK.md`: after its insert a producer reads the table's size, and above `high_water_rows` (200,000) it waits in a `GenServer.call` that the flusher answers once the drain has made room for it under the mark. The producer is the relay process, so the peer is slowed through TCP; the row is buffered before the wait, so nothing is shed; a flusher that is restarting is asked again, and its exit never reaches the relay. The room above `low_water_rows` (100,000) is divided per tenant: the buffer counts buffered rows per tenant, and a tenant that holds more than its share (the high mark divided by the tenants with rows buffered) is held from low water, while the others are held only from high water; a tenant alone has the whole mark. Pinned by `test/alternera/proxy/websocket_message_buffer_watermark_test.exs` and `test/alternera/proxy/websocket_message_buffer_tenant_rows_test.exs`. The marks are sized from the load tiers recorded in that document (the heavy tier's peak is under the high mark); no load test has run with the watermark in place. **Behaviour change:** past its mark, and for as long as the database is away once it is reached, WebSocket traffic that is being recorded stalls instead of the buffer growing. |
| H1-4 | **FIXED** | `H1PoolForwarder.handle_parsed_request/2` no longer hands a request with the WebSocket handshake headers off before the rule engine: it runs the rules and the mock match like any request and leaves for `WebSocketUpgrade` from `forward_after_mock_check/2`, where a request no mock answered would be forwarded. A rule's request transformations therefore apply to it, a matching mock answers it, and on the forward door a `rewrite_host` rule moves its dial through the client-SSRF guard; on a reverse site `WebSocketUpgrade.reverse_dial_override/1` still pins the dial to the fixed upstream. When the upstream declines the upgrade, the bytes of its answer that were relayed are recorded as the response body (`declined_body/2`, unchunked and cut at the declared length). Pinned by `test/alternera/proxy/streaming/h1_pool_forwarder_ws_dressed_request_test.exs`; the failing tests showed a rule's header missing upstream, a dead upstream dialed past a matching mock, and a `200` recorded with no body. This reverses a documented design ("nothing applies to a WebSocket"). The audit half followed: the handshake's exchange row carries what the rules did (`WebSocketUpgrade.put_rule_fields/2`), so its rule executions are written, and a spy it matched is evaluated against the answer the client got and leaves a test execution (`put_spy_test_info/6`); pinned by the same test file. **Left, and decided:** the handoff claims no `StreamBudget` slot (a WebSocket holds a tenant connection slot for its whole life, and the budget is sized for HTTP/2 streams); response transformations do not run and the spy's result headers are not added to a `101`. **Closed since (2026-12-25):** because the response steps do not run, a declined upgrade is no longer relayed as received when a pipeline is on the request: a 2xx is answered `502`, any other status goes out without its body and with five of its headers (`WebSocketUpgrade.declined_answer/2`). **Left:** the exchange row records the request as dialed, where a plain request records the client's original target; a declined upgrade is still relayed only as far as the bytes that arrived with the head, then closed. **Behaviour change:** a tenant's rules and mocks now act on real WebSocket handshakes too: a mock whose conditions a handshake meets answers it instead of upgrading. Not run: the Autobahn suites and the live WebSocket system tests. |
| REC-1 | **FIXED** | `Compression.streaming_decompress_chunk_capped/3` hands the output budget to the brotli and zstd decoders, which are driven step by step through their NIFs and stop within one brotli window (16 MiB at most) or one 128 KiB zstd buffer of it. `InspectionBuffer` and `StreamingBodyCollector` decode through it too, so no caller decodes `br` or `zstd` traffic unbounded. Pinned by `test/unit/compression_test.exs`, `test/alternera/streaming_body_collector_test.exs` and `test/alternera/proxy/streaming/inspection_buffer_test.exs`. The failing test measured the ratio: under 16 KiB of either coding returned 32 MiB against a 1 MiB budget. |
| INT-1 | **FIXED, with a residual** | Every `:xmerl_scan` of traffic goes through `Alternera.SafeXml.scan/2`: a first read with `:xmerl_sax_parser` (no atoms, nothing fetched) refuses any `DOCTYPE` and any document that would create more than 1,000 new atoms, and new atoms must fit a node-wide budget of half the atom table. Pinned by `test/alternera/safe_xml_test.exs`, `test/alternera_web/xml_formatter_test.exs` and `test/alternera/testing/condition_evaluator_xml_safety_test.exs`. **Residual:** the budget can still be spent by traffic, about 500 documents of 1,000 new names each; after that XML with unseen names is neither matched nor prettified until the node restarts. The node no longer stops. Removing the residual means matching and formatting without xmerl's atom-named tree. |
| H2-1 | **FIXED** | `H2HolderCodec` resets a stream whose window-queued response has sent no byte for the inbound send timeout (30 s) and aborts its upstream side, and caps the queues of one connection at 64 MiB together; the stream that would cross the cap is reset. Pinned by `test/alternera/proxy/streaming/h2_holder_codec_send_stall_test.exs`. A client that drains a little within every timeout is not reset; it holds at most the cap per connection. |
| H2-2 | **FIXED, with a residual** | The same deadline ends the wait of a paused bridge translator: the codec kills it, which returns its HTTP/1.1 pool worker, and resets a stalled upstream HTTP/2 stream. Pinned by the same test file (the upstream connection is seen to close). **Residual:** the hold is now 30 seconds per stream, not unlimited, but a client that keeps opening and stalling streams can still occupy a site's sixteen pool workers; closing that needs a per-client share of the pool. |
| H2-3 | **FIXED** | `H2HpackCodecPair.decode/2` refuses a decoded header list over 64 KiB (RFC 9113 §6.5.2 accounting) on both hops, answered with `GOAWAY(ENHANCE_YOUR_CALM)`; both hops advertise it as `SETTINGS_MAX_HEADER_LIST_SIZE`; the reassembled header block is capped at 256 KiB, which bounds the decode that precedes the measurement. Pinned by `test/alternera/proxy/streaming/h2_hpack_codec_pair_test.exs`, `h2_holder_codec_protocol_error_test.exs` and `h2_connection_holder_test.exs`. |
| H2-4 | **FIXED** | `H2HolderCodec` counts client resets of streams it is still working on against a per-connection allowance (burst 1,000, refilled at 33 a second) and ends the connection with `GOAWAY(ENHANCE_YOUR_CALM)` past it. Pinned by `test/alternera/proxy/streaming/h2_holder_codec_reset_limit_test.exs`. The allowance is per connection, so the tenant's connection quota is what bounds the total. |
| H2-5 | **FIXED** | The receive windows are real and enforced on both hops. `H2FlowControl` keeps a window as what the peer may still send: the size it was advertised, less the DATA that arrived, plus every `WINDOW_UPDATE` sent (`window_update_sent/3`; before, the windows were only ever decremented). `H2HolderCodec` and `H2ConnectionHolder` ask `check_recv/3` before they accept a DATA frame: a frame past its stream's window resets the stream with `RST_STREAM(FLOW_CONTROL_ERROR)`, a frame past the connection's window ends the connection with `GOAWAY(FLOW_CONTROL_ERROR)`. The codec's model starts at what its SETTINGS and first `WINDOW_UPDATE` give a client (4 MiB each); the holder's at the stream window `H2Connector` advertised and the connection target it grows to. Pinned by `test/alternera/proxy/streaming/h2_flow_control_test.exs`, `h2_holder_codec_recv_window_test.exs` and `h2_connection_holder_test.exs`. Not run: h2spec, the HTTP/2 load tests and the live system tests, which is where a false refusal of a compliant peer would show. |
| H2-6 | **FIXED** | On the forward door `H2HolderCodec.resolve_forward_target/2` settles a stream's target before the rules run, and it does so for each stream: an absolute URI in `:path` is folded into `:authority`, `:scheme` and `:path`, the port left out when it is the scheme's default; otherwise the stream's own `host` field replaces `:authority` where `H2HostOverride.for_stream/3` says it names the target (on a cleartext entry point when it differs from `:authority`, on any entry point when `:authority` carries the proxy's own port); otherwise the connection's host override does, but only for a stream that names nothing of its own, its `:authority` being the one the first stream dialed (`dialed_authority`) or one on the proxy's own port. A `host` field that disagrees with the result is set to it. Rules, test matching, the recorded URL and the dial read that one `:authority`, and `extract_upstream_target/2` no longer lets the override win over it, so a `rewrite_host` rule moves the dial on such a connection too. `Http2Handler` asks the same `H2HostOverride` rule for a connection's first stream. Pinned by `test/alternera/proxy/streaming/h2_holder_codec_effective_target_test.exs` and `h2_host_override_test.exs`. **Behaviour change:** rules and mocks written for the target host now apply to an h2c request that names it in `:path` or `host`, where before the rules of the host in `:authority` ran; the recorded URL is the target's (it used to be the client's `:authority` followed by the absolute URI); the upstream receives the target as `:authority`; a later stream of a connection that names another host, in `host` or in `:authority`, is served, matched and recorded as that host, where it used to be the first stream's. **Not done:** a `host` that contradicts `:authority` is not refused, because on a cleartext connection that is how a client behind a relay names its target; it is overwritten instead. Not run: the live h2c system tests, including those through the relay. |
| REV-9 | **FIXED** | Both items. `H2HolderCodec` sets a `host` field that contradicts `:authority` to `:authority` on a reverse stream too (`resolve_forward_target/2`, as H2-6 does on the forward door), so an HTTP/2 upstream of a `:preserve` site is not handed two names. `HttpUtils.parse_host_port/1` takes `[v6]`, `[v6]:port` and a bare IPv6 literal; it used to raise on them, and the forwarder's rescue then served the request with every rule skipped. Pinned by `test/alternera/proxy/streaming/h2_holder_codec_host_field_test.exs` and `test/alternera/proxy/http_utils_host_port_test.exs`. |
| H2-10 | **FIXED** | The encoder's HPACK table stops at 64 KiB however much the peer's `SETTINGS_HEADER_TABLE_SIZE` offers (`H2HpackCodecPair.apply_settings/2`); an `:authority` whose port is outside 1 to 65535 is refused and the stream reset (`parse_authority/2`). Pinned by `h2_hpack_codec_pair_test.exs` and `h2_holder_codec_effective_target_test.exs`. A stream held for its body claims its `StreamBudget` slot when it is held (`H2HolderCodec.hold_stream/5`): the forward carries the slot over (`open_held_upstream_stream/3`), a mock answer returns it, and a tenant at its budget has the stream refused with `RST_STREAM(REFUSED_STREAM)`; pinned by the "held for its body" tests of `h2_holder_codec_dispatch_test.exs`. The budget is a count, so what it bounds is held streams, each up to the tenant's body cap, not bytes. An upstream's `GOAWAY` is no longer relayed to the client: the holder already resets its streams above the upstream's last id with `REFUSED_STREAM` and lets the others finish, and the client's connection carries on (`h2_holder_codec_upstream_goaway_test.exs`). Every header block sent to a client goes out as `HEADERS` plus `CONTINUATION` frames when it is larger than the client's `SETTINGS_MAX_FRAME_SIZE` (`H2HolderCodec.headers_frames/4`, pinned by `h2_holder_codec_response_headers_frame_size_test.exs`). Holder selection reads each holder's load from an `:atomics` array registered as the holder's registry value and makes no call to a holder (`H2ConnectionHolder.published_capacity/1`, `publish_load/1`; pinned in `h2_connection_holder_test.exs` with a registrant that never answers a call). Not run on these: h2spec, the HTTP/2 load tests. |
| H1-8 | **FIXED** | A response rule cannot change, remove or add `Content-Length` or `Transfer-Encoding`; `ResponseRuleTransforms.pin_framing_headers/2` keeps the upstream's, on every streaming path. Pinned by `test/alternera/proxy/streaming/response_rule_transforms_test.exs`. Also done: `body_inspect_max_bytes` is at most 2 MiB and `body_match_max_bytes` at most 1 MiB (`Defaults.body_inspect_max_bytes_ceiling/0`, `body_match_max_bytes_ceiling/0`), refused above that on a save and clamped by the `Settings` getters on a read, so a value stored earlier is bounded too. The inspection buffer has to stay below the HTTP/2 per-stream window of about 4 MiB or an upstream stalls before it can fill; the match buffer is held before the request is forwarded. Pinned by `test/alternera/accounts/tenant_body_buffer_limits_test.exs`. **Behaviour change:** a tenant that inspected bodies over 2 MiB, or matched on bodies over 1 MiB, is cut to those sizes. Decided and left: upstream HTTP/1.1 sockets get no `send_timeout` (a blocked write is ended by the tracker's idle sweep, and `send_timeout` bounds one whole `send` call, so it would cut a large single write to an upstream that is slow but taking bytes unless the writes are split first). Pools are bounded per tenant: a tenant holds at most 1,000 H1 pools (`H1ConnectionPool.max_pools_per_tenant/0`), and a spawn at the bound first terminates the tenant's idle pool used longest ago; a pool with a caller in flight is never terminated and nothing is refused. Pinned by `h1_connection_pool_key_cap_test.exs`. The order is unchanged: a pool is still spawned before the SSRF check, because the check runs at the dial where the refusal is answered and recorded, and running it at acquire would put a DNS lookup in the HTTP/2 codec's event loop on the bridge path; what a refused target leaves behind is now one of at most 1,000 idle pools. The 1,000 is a choice made here. A tenant row that holds a body cap above its maximum from before the maximum existed shows the maximum in the Proxy Settings card (form and read-only view), so the card can be saved and the next save stores it. |
| TLS-7 | **FIXED** | `CertificateHelper.generate_ca_certificate/1` checks the key size (2048 to 4096) and the validity (1 to 7300 days) before `openssl` runs; a CA key is written through `write_private_key_file!/2`, which closes the directory (`0700`) and restricts the empty file (`0600`) before the key goes in. Pinned by `test/alternera/ssl/certificate_helper_limits_test.exs`. Also done: a change of a tenant's `ssl_verification_mode` or skip list retires its pooled upstream connections on every node (`SettingsCache.put_settings/4` calls `PoolManager.retire_pools/2`), and so does deleting an upstream CA (`SSL.Notifiers.RetireUpstreamPools`, `PoolManager.retire_pools_everywhere/2`); a retirement is never refused because a drain is running. Pinned by `settings_cache_verification_retires_pools_test.exs`, `upstream_ca_certificate_retires_pools_test.exs` and the `retire_pools/2` tests of `pool_manager_test.exs`. A dial with no tenant is verified against the system roots and for the hostname on HTTP/2 and WebSocket (`CertificateVerifier.default_ssl_options/1`), where it went out with `verify_none`. The value of an option `:ssl.connect` refuses is taken out of the error before it is logged (`CertificateVerifier.scrub_connect_error/1` at the three dial sites; OTP answers `{:options, {:key, value}}`, confirmed). Both pinned by `certificate_verifier_no_tenant_test.exs` and `websocket_upgrade_test.exs`. A socket error before the resumption handshake no longer latches session resumption off for the listener: the latch is set only when the socket still answers (`SessionTickets.setup_failed/2`, pinned by `session_tickets_socket_error_test.exs`); the handshake pool's reclaim closes a pending socket in that window, which made the old latch reachable. The three items that needed a decision, decided 2026-10-04: a client certificate's fingerprint stays its tenant's after a delete (`SSL.ProxyClientCertificateTombstone`, written by the `:destroy` action in its own transaction): another tenant cannot register a certificate this tenant holds or has deleted, and both refusals are the one error `certificate_not_registrable`, which names neither the case nor the tenant; pinned by `proxy_client_certificate_tombstone_test.exs`. A certificate deleted before the change has no tombstone, and two tenants registering at the same moment still meet the generic uniqueness error. The client address a relay channel asserts is recorded only for a client with the new `relay_client_address` permission, off by default with no backfill (`Proxy.RelayClientAddressAccess`, `SecureIngress.asserted_address/2`); without it the channel is served and the observed address recorded; pinned by `relay_client_address_access_test.exs` and `secure_ingress_preamble_test.exs`. **Behaviour change:** the client an existing relay connects as has to be given the permission, or its rows record the relay's address. The plain leg closes a `CONNECT` whose inner handshake fails instead of relaying it blind (`Connect.perform_ssl_handshake`, `fallback_to_tunnel/6` removed), as the TLS leg did; pinned by `test/integration/connect_failed_inner_handshake_test.exs`. **Behaviour change:** a protocol that is neither TLS nor HTTP no longer gets through `CONNECT` to an intercepted host; such a host has to be passed through. |
| INT-11 | **PARTLY FIXED** | Done: `:create` on `CompiledModule` and `CompiledTestModule` is system-only (`forbid_if always()` under the existing system bypass); both compilers already wrote as the system actor and neither resource has an update action. Pinned by `test/alternera/compiled_bytecode_write_policy_test.exs`, which showed a tenant admin and a developer creating rows before the change. Also done: clearing `is_secret` on a variable never reveals the stored value, for any role. `Variable`'s `:update` no longer decrypts: an update that turns the flag off has to carry a new value, which replaces the ciphertext, and without one (or with an empty value or the mask) it is refused with an error on `value`. Pinned by `test/alternera/testing/variable_secret_flag_test.exs`. Also done: a request made by this node (a probe, a token fetch, a replay) reads a response body up to 32 MiB (`Proxy.ResponseBodyLimit`, `Defaults.max_decompressed_body_bytes/0`), ends with an error past that and closes the connection; pinned by `response_body_limit_test.exs` and `replay_executor_direct_test.exs`, the path through the proxy itself only by the shared module. Open: compiled versions are not purged from the code server. Each version is a module of its own and none is ever unloaded; purging one is not a local change, because `RuleEvaluator` caches the module name per version and a client can pin an older version, so a purged module turns a cached call into an `UndefinedFunctionError` unless the cache, the pins and the purge agree. The recording rate limit is by design. A `developer` can still put a secret variable into a probe's URL or headers and so send it where they choose; the flag keeps a secret out of the UI, the API and the MCP tools, not away from someone who may author tests. |
| INT-3 | **FIXED** | `ReplayModal` checks `MaskingAccess.unmasked?/2` on send: a viewer who may not see masked values gets the recorded value of a masked header or query row, and a body with masked content, replayed to the recorded scheme, host and port only; a send that would carry them elsewhere is refused and logged. Pinned by `test/alternera_web/live/proxy_monitor/masking_reveal_test.exs`. Replay is not gated on a role, and an upstream that echoes a request header in its response body still shows it to the viewer unless a body pattern masks it. |
| INT-4 | **FIXED** | `Importer.validate/3` masks each stored test under the actor's scope before diffing (`TestMasking.mask/2`, and `Exporter.effective_body/3` for a file-stored body); no actor reads masked; the MCP `import_validate` tool now passes its actor. Pinned by `test/alternera/export_import/import_preview_masking_test.exs` and `test/alternera_web/controllers/import_preview_masking_test.exs`. The preview is not gated on a write role: it now shows nothing a read of the test does not. |
| INT-5 | **FIXED** | The CREATE, UPDATE and DELETE headers act for forward-door clients only: `AutoMockDispatch.mutation?/2` and `dispatch/5` take the connection's reverse context, and on a reverse site nothing is created, updated or deleted. A client's URL filter is matched through `RegexCache.match_untrusted/2`, under the match limit and outside the compiled-pattern cache. Pinned by `test/integration/reverse_proxy_recording_test.exs`, `test/integration/reverse_proxy_h2_test.exs`, `test/alternera/testing/auto_mock_creator_test.exs` and `test/alternera/regex_cache_untrusted_test.exs`. On the forward door the headers act only for a client that has `test_control_headers` set (off by default, on the client form and the MCP tools): `AutoMockDispatch.mutation?/4` and `dispatch/6` take the connection's `auth_info` and ask `Testing.TestControlAccess.allowed?/2`, which reads the flag for each request that carries a control header and answers false when the read fails. Pinned by `test/alternera/testing/auto_mock_dispatch_test.exs`, `test/alternera/proxy/streaming/h1_pool_forwarder_test.exs`, `test/alternera/proxy/streaming/h2_holder_codec_dispatch_test.exs` and `test/alternera/accounts/client_test_control_headers_test.exs`. **Behaviour change:** existing clients are not opted in, so a suite that creates its mocks with the headers stops creating them until its client is; the system-test and load-test setup and the test API's minted identities opt their own users in. Decided: no backfill, the opt-in stays off for clients that existed before it. The first live run found one path the opt-in had closed for everyone: an h2c prior-knowledge connection authenticated by its source address reached the codec with an empty `auth_info`, so its client was unknown and the headers were ignored. `HttpProxyServer` now hands the codec the identity the address resolved, as HTTP/1.1 and the TLS leg do; such a connection also gets its client's pinned versions and recording opt-out, which it did not have. Pinned by `test/integration/forward_proxy_h2c_auth_test.exs` and, live, by `system_test/streaming_h2_auto_mock_dispatch_test.exs`. The system-test bootstrap opts its two clients in before a file's first request (`SystemTestHelper.opt_in_system_test_clients/0`); before, only a suite that asked the helper for the user converged a database seeded without the flag. The four places where rule body matching (added on `main` after the review) asks whether a request is an auto-mock mutation ask `AutoMockDispatch.mutation?/4` too, so a header from a client that may not send it does not take the request past a mock there either; pinned at both doors by the "test-control header" tests of `h1_rule_body_match_test.exs` and `h2_rule_body_match_test.exs`. |

The HTTP/2 fixes were not run against the h2spec conformance suites or
the load tests, which need a live proxy; they change hot-path code in
`H2HolderCodec` and, for H2-5, in `H2ConnectionHolder`. A first targeted
run of 25 system-test files against a live proxy (2026-10-04) covered the
h2c, flow-control, bridge, WebSocket, reverse, rule and auto-mock paths; it
found the INT-5 defect described in that row and nothing else on this
branch.

## Method

Read-only code review, split by trust boundary into six passes: the forward
door, the reverse door, HTTP/2, HTTP/1.1 with pooling and WebSocket, TLS and
certificates, and interception with recording. Each pass started from the
matching chapter of `docs/internals/` and verified against `lib/`.

Threat model:

1. unauthenticated network clients of the data-plane ports;
2. an authenticated client of one tenant attacking another tenant or the node;
3. a hostile upstream server, or a network attacker between proxy and upstream;
4. a tenant member acting above their role (`log_viewer` reads traffic masked,
   `developer` authors tests, `tenant_admin` authors rules and settings).

Verification levels used below:

| Label | Meaning |
|---|---|
| **Traced twice** | Found in one pass and re-traced independently in the code. |
| **Traced once** | Traced end to end in one pass; not re-checked. |
| **Suspected** | The code gap is real; the outcome depends on behaviour that needs a runtime test. |

Not re-reported: the fixed items in `docs/SECURITY_AUDIT.md`, the triage in
`docs/SOBELOW_TRIAGE.md`, and the register in `docs/CONFORMANCE_FINDINGS.md`
(open there: F6, F14, F24).

## Priority list

| # | ID | Finding | Who can trigger it | Verified |
|---|---|---|---|---|
| 1 | REV-1 | **Fixed.** h2c upgrade on the plain reverse listener drops the pinned-site context; :8080 becomes a forward proxy acting as the tenant | Anonymous | Traced twice |
| 2 | TLS-1 | **Fixed.** A `CONNECT` with a non-UTF-8 host crashes the unsupervised certificate manager; interception stays broken for all tenants until restart | One client | Traced twice, crash reproduced in a test |
| 3 | REC-1 | **Fixed.** Brotli and zstd decompression is capped on input, not output | Hostile upstream, on by default | Traced twice |
| 4 | INT-1 | **Fixed, with a residual.** XML bodies are parsed with xmerl defaults: external DTD paths are read from disk and tag names become atoms | Hostile upstream or client | Options traced twice, crash suspected |
| 5 | H2-1…4 | **Fixed** (H2-2 with a residual). HTTP/2: no decoded header-list limit, no rapid-reset limit, no aggregate bound or deadline for a zero-window client | Anonymous on the reverse door | Traced twice |
| 6 | INT-3 | **Fixed.** Replay sends recorded masked values to a URL the viewer can edit | `log_viewer` | Traced twice |
| 7 | INT-4 | **Fixed.** Import preview returns existing tests unmasked | Any tenant member | Read traced twice, diff output traced once |
| 8 | FWD-1 | **Fixed**, with residuals; see Remediation status. A tenant can claim any unregistered source address, and an IP match overrides explicit credentials | Tenant admin or developer | Traced twice |
| 9 | INT-5 | **Fixed.** `ALTERNERA-TEST-*` headers mutate tests with no direction or identity check | Anonymous on the reverse door | Traced twice |
| 10 | H1-1 | **Fixed.** Bytes after a `Content-Length` response stay buffered and the upstream connection is re-pooled | Needs an injection bug in the origin | Traced twice, reproduced in a test |
| 11 | FWD-2 | **Fixed.** The SSRF guard and the dial resolve the hostname separately | Client who controls a DNS name | Traced twice |
| 12 | FWD-3 | **Fixed.** The failed-auth limiter does not stop password guessing on plain HTTP/1.1 requests | Anonymous | Traced twice |
| 13 | INT-6 | **Fixed.** `compiler_options` from the test API is interpolated into generated source | Tenant admin, only with test mode on | Traced twice |
| 14 | REV-2 | **Fixed**, with a residual. Reverse-site upstreams are unvalidated and exempt from the SSRF guard, rule rewrites included | Tenant admin | Traced once |

---

## Forward door

### FWD-1. Source-address claims are unvalidated and IP authentication beats explicit credentials

- **Status:** fixed, with residuals: see Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** high where tenant admins do not trust each other; not applicable to a single-organisation installation.
- **Verified:** traced twice.
- **Where:**
  - `lib/alternera/accounts/proxy_ip_address.ex:40-56` — create accepts any syntactically valid address; the policy at `:95-103` admits `tenant_admin` and `developer`.
  - `lib/alternera_web/live/tenant_show/clients_tab.ex:546-564` — the UI passes the address straight through.
  - `lib/alternera/proxy/authenticator.ex:153-185` — IP evidence is evaluated first; with `auth_match: :any` (or methods `[:ip]`) the `Proxy-Authorization` header is never read.
  - `lib/alternera/proxy/http_proxy_server.ex:1442` — the streaming front door calls that path. The comment at `:1436` says a present header is validated on IP hits; that holds for `:all` only.
- **Attack:** tenant A registers the egress address of tenant B's Basic-auth clients. Every request from that address now resolves to A's client. B's plain-HTTP traffic is recorded under A and runs A's rules and mocks; B's `CONNECT` targets are visible to A, and B's HTTPS either fails (A's CA) or is tunnelled blind if A lists the hosts in `ignored_hosts`.
- **Limits:** an address some tenant already registered cannot be claimed (unique index on `ip_address`, migration `20250820152747`). B's proxy credentials are not captured: the header is scrubbed before recording (`h1_pool_forwarder.ex:2428`, `connect.ex:2040`). The uniqueness error does tell A that some tenant holds the address.
- **Related:** the same shape applies to the companion relay's or a fronting load balancer's address, and to loopback when a local front connects from 127.0.0.1.
- **Fix:** evaluate a presented credential before ambient IP evidence, the way the relay channel already does (`Authenticator.resolve_credential_identity/1`); refuse, rather than override, when the credential names a different user. Consider restricting address claims to an operator role.

### FWD-2. The SSRF guard resolves the name, then the dial resolves it again

- **Status:** fixed, hardening included. The description below is the behaviour at the reviewed commit.
- **Severity:** medium-high. Reaches loopback, private ranges and the metadata address from the node.
- **Verified:** traced twice (found independently in three passes).
- **Where:**
  - `lib/alternera/proxy/ssrf_protection.ex:67-119` — `validate_connection/3` resolves with `:inet.getaddrs/2` and checks the answers.
  - Dials by hostname afterwards: `lib/alternera/proxy/connect.ex:482-487`, `lib/alternera/proxy/streaming/h1_connection.ex:740-742` then `:803` and `:1045`, `lib/alternera/proxy/streaming/h2_connector.ex:219-221` then `:290` and `:308`, `lib/alternera/proxy/streaming/websocket_upgrade.ex:983` then `:1007` and `:1036`, `lib/alternera/proxy/replay_executor.ex:184` then `:209`.
- **Attack:** an authenticated client (or, for direct replay, any tenant member) uses a name whose first answers are public and whose next answer, with TTL 0, is `127.0.0.1` or `169.254.169.254`.
- **Fix:** resolve once, validate, and connect to the validated address tuple, keeping the name for SNI, hostname verification and the `Host` header.
- **Hardening, same module:** `validate_ip/1` has no arms for 6to4 (`2002::/16`), Teredo (`2001::/32`) or the local-use NAT64 prefix (`64:ff9b:1::/48`). These matter only where a translating gateway exists.

### FWD-3. The failed-auth limiter does not gate credential verification on HTTP/1.1 requests

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** traced twice.
- **Where:**
  - `lib/alternera/proxy/http_proxy_server.ex:1433-1464` — `authenticate_for_streaming/2` runs `Authenticator.authenticate/2` first.
  - `:1616-1627` — `AuthRateLimiter.blocked?/1` is consulted only afterwards, to choose between 407 and 429.
  - The same order on the TLS leg: `:1022-1034` and `:1137-1154`.
  - Correct order elsewhere: `:2387` (`CONNECT`), `lib/alternera/proxy/http2_handler.ex:298` (h2c; its comment says it mirrors the H1 order), `lib/alternera/proxy/secure_ingress.ex:1284`.
- **Effect:** a blocked source keeps getting its guesses checked, and a correct guess is admitted. Each guess against an existing username also costs a Bcrypt verification, and each guess against an unknown one a database read, both unmetered.
- **Fix:** check `blocked?/1` before authenticating whenever the request carries a credential, in `authenticate_for_streaming/2` and `tls_leg_require_password/6`.

### FWD-4. PROXY protocol v1 reader has no length bound and does not validate the address

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** low; applies only with `PROXY_PROTOCOL_ENABLED`, where the port must already be reachable from the load balancer alone.
- **Verified:** traced once.
- **Where:** `lib/alternera/proxy/http_proxy_server.ex:3002-3024` reads one byte at a time into an accumulator until CRLF, with a per-byte timeout and no total size; `:3026-3041` returns the source field as an unparsed string.
- **Effect:** a peer that sends `PROXY ` and then bytes without CRLF grows the accumulator without limit. The returned string becomes the client address used as an ETS key, in log lines and in recorded rows.
- **Fix:** cap the line at 107 bytes (the v1 maximum) and parse the address with `:inet.parse_strict_address/1`.

### FWD-5. Plain leg has no overall deadline for the request head

- **Status:** fixed, with a budget for unauthenticated connections in place of a per-address cap. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** low; documented in `docs/internals/chapters/inbound-lifecycle.adoc`.
- **Verified:** traced once.
- **Where:** `lib/alternera/proxy/http_proxy_server.ex:1830-1842` gives each `recv` a fresh `initial_request_timeout_ms` (30 s); the TLS leg carries one deadline for the whole head.
- **Effect:** a pre-authentication connection lives until the tracker's idle sweep. With `max_connections_per_ip` 1,000 and `max_total_connections` 5,000 (`config/config.exs:228`, `:322`), five source addresses can hold every slot on the node with almost no traffic.
- **Fix:** one head deadline on the plain leg, as on the TLS leg; consider a lower per-address cap for connections that have not authenticated.

### FWD-6. Username enumeration by timing

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** low.
- **Verified:** traced once.
- **Where:** `lib/alternera/proxy/authenticator.ex:589-619` — an unknown username returns without a Bcrypt verification.
- **Fix:** call `Bcrypt.no_user_verify/0` on the miss path.

### FWD-7. `ProxyIpAddress` create does not check that the client belongs to the tenant

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** low.
- **Verified:** suspected.
- **Where:** `lib/alternera/accounts/proxy_ip_address.ex:42` accepts `client_id` and `tenant_id` independently; the policy checks membership in the row's tenant only. The foreign key references `clients.id` alone. `Authenticator.active_ip_query/0` (`authenticator.ex:770-792`) takes the tenant from the address row and the user, methods and versions from the client.
- **Effect if reachable:** a tenant admin who knows another tenant's client id can satisfy that user's `:ip` factor under `auth_match: :all` for an address of their choice, and can fill that user's ten-address quota. The id is a UUID and not otherwise disclosed.
- **Fix:** validate on create that the client's `tenant_id` equals the row's.

---

## Reverse door

### REV-1. h2c upgrade on the plain listener loses the reverse context

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** critical. Unauthenticated, default settings.
- **Verified:** traced twice. No test covers h2c on the reverse door.
- **Where:**
  - `lib/alternera/proxy/streaming/h1_pool_forwarder.ex:428-437` — the h2c branch is taken on any cleartext inbound whose tenant allows `:h2c`.
  - `lib/alternera/settings.ex:208` — `:h2c` is in the default inbound set.
  - `h1_pool_forwarder.ex:3406-3422` — `do_handoff_to_h2c_upgrade/3` passes scheme, client address, connection id and `auth_info`, and no `reverse:`.
  - `lib/alternera/proxy/streaming/h2c_upgrade.ex:153-169` — the holder options have no `:reverse` key.
  - `lib/alternera/proxy/streaming/h2_holder_codec.ex:369`, `:1199`, `:5136-5158` — with `reverse` nil the per-stream site check is a no-op and the upstream is the client's `:authority`.
  - `lib/alternera/reverse_proxy/ingress.ex:475-480` — the ingress expects an h2c holder to take the socket.
- **Attack:** an anonymous client sends one request on :8080 with a registered site's `Host`, `Connection: Upgrade, HTTP2-Settings`, `Upgrade: h2c` and `HTTP2-Settings`. After the 101, every later stream is dialled to whatever `:authority` it names.
- **Effect:** forward-proxy authentication is bypassed. The traffic is attributed to and recorded under the site's tenant, and that tenant's rules and mocks run. One pass also reports that the tenant's upstream client certificate is attached (`h2_holder_codec.ex:5175-5183`); that part was not re-traced.
- **Limits:** the client SSRF guard still applies, because the connection is not `reverse_trusted?`. :8443 is unaffected: the branch requires a cleartext socket.
- **Fix:** refuse `Upgrade: h2c` when `state.reverse` is set, or thread `reverse:` through `H2cUpgrade.execute_upgrade/5` into the holder options. Add a test that a later stream with a foreign `:authority` gets 421.

### REV-2. Site upstreams are unvalidated and reverse dials skip the SSRF guard

- **Status:** fixed, with a residual: see Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** high as a design exposure; a vulnerability wherever tenant admins are not trusted with the proxy host's network.
- **Verified:** traced once (the rule-rewrite part was found independently in two passes).
- **Where:**
  - `lib/alternera/proxy/reverse_site.ex:269-286` — `upstream_host` is a free string with a length limit only.
  - `lib/alternera/proxy/streaming/h1_connection.ex:735-736`, `lib/alternera/proxy/streaming/h2_connector.ex:135-140`, `lib/alternera/proxy/streaming/websocket_upgrade.ex:973-977` — the guard is skipped for reverse dials.
  - `lib/alternera/proxy/streaming/h1_pool_forwarder.ex:7018-7045` and `:3035-3064` — `reverse_trusted?` depends on the connection, not the target, and a `rewrite_host` / `rewrite_url` rule wins over the fixed upstream.
  - `lib/alternera/self_loop_guard.ex:50-62` — the one remaining guard is a literal string match.
- **Facts:** a tenant admin can store `127.0.0.1:4000`, `169.254.169.254:80` or any private address as a site upstream; any internet client then reaches it through the site's hostname and the responses are recorded for the admin to read. A rule that rewrites the host on reverse traffic is dialled unchecked as well. `SelfLoopGuard` does not catch the node's own non-loopback address, `localhost.`, non-dotted IPv4 forms, a name resolving to loopback, or port 4000.
- **Fix:** validate the upstream host at save; add an operator-level deny/allow policy for reverse upstreams, resolved and checked at dial, with loopback, link-local, metadata and the node's own addresses denied by default; compute `reverse_trusted?` as "reverse and target not rewritten" (`reverse_rule_rewrote_target?/1` exists).

### REV-3. HTTP/1.1 keep-alive requests are never re-matched against the pinned site

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** medium-high.
- **Verified:** traced twice.
- **Where:** `lib/alternera/reverse_proxy/ingress.ex:131-149` resolves the site from the first head. `h1_pool_forwarder.ex:362-382` runs later requests with no site check; the module has no reference to `SiteCache`. Rules and mocks match on the client's `Host` (`:1203-1221`); `:preserve` forwards it verbatim (`:3116`); `X-Forwarded-Host` carries it (`:3141-3146`).
- **Attack:** the first request names the site; the second, on the same connection, carries any `Host`.
- **Effect:** the origin receives an arbitrary `Host` (default `:preserve`) or `X-Forwarded-Host`. The tenant's host-conditioned rules and mocks become reachable by anonymous clients. `CONNECT` and a missing `Host` are refused on the first request only (`ingress.ex:211-214`, `:356-373`).
- **Not cross-tenant:** the dial, the tenant, the quota and the recording stay the pinned site's.
- **Fix:** when `state.reverse` is set, repeat the ingress route check per request: `Host` required and valid, `SiteCache.match/1` equal to `reverse.site_id`, `CONNECT` refused.

### REV-4. Absolute-form target with a non-http(s) scheme bypasses the foreign-authority check

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** suspected (the proxy side is traced; the `decode_packet` shape and origin behaviour need a runtime test).
- **Where:** `lib/alternera/proxy/streaming/http1_request_parser.ex:174-179`, `lib/alternera/reverse_proxy/ingress.ex:391-393`, `h1_pool_forwarder.ex:2699-2704`.
- **Fix:** accept only origin-form, `*` for `OPTIONS`, and http(s) absolute-form on the reverse door.

### REV-5. Slow keep-alive heads against shared quotas

- **Status:** fixed, with residuals: every head has an overall deadline and a site has a connection cap of its own. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** traced once.
- **Where:** `h1_pool_forwarder.ex:2347-2366` (per-`recv` timeout, no overall deadline), `:6889-6897` (each byte refreshes tracker activity), `ingress.ex:64` (the 30 s deadline covers the first head only), `lib/alternera/proxy/connection_admission.ex:289-333` (one tenant counter for both doors).
- **Effect:** anonymous connections that send one request and then trickle the next head hold their slots indefinitely. That exhausts a tenant's `max_concurrent_connections` and refuses its authenticated forward-clients. There is no request-rate limit on the door, and every anonymous request writes rows and bodies into the tenant's storage.
- **Fix:** the same overall deadline on every keep-alive head; consider a separate reverse-door share of the tenant quota or a per-site cap.

### REV-6. Forwarded-header policy gaps on HTTP/1.1

- **Status:** fixed: with `forward_headers` on, the proxy's own values replace every client copy, the `X-Forwarded-For` chain included. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium-low.
- **Verified:** traced once.
- **Where:** `h1_pool_forwarder.ex:3171-3176`, `:3292-3306` (first matching line replaced, later ones kept), `:3149` (`forward_headers: false` strips nothing), `websocket_upgrade.ex:828-860`.
- **Effect:** a client can send `X-Forwarded-Proto` twice and the origin sees both. `X-Forwarded-For` is appended to the client's chain, so the leftmost entry is client-controlled. `Forwarded`, `X-Real-IP` and similar pass through. The H2 path drops all client copies correctly (`h2_holder_codec.ex:5232-5254`).
- **Fix:** remove every client instance before appending the proxy's own, whether or not `forward_headers` is on.

### REV-7. Hostname claims

- **Status:** fixed, with residuals: wildcard breadth, addresses, the application's own hostname and a per-site cap. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium-low; depends on DNS.
- **Verified:** traced once.
- **Where:** `lib/alternera/proxy/reverse_site/validations/hostname_syntax.ex:62-66`, `lib/alternera/proxy/reverse_site/changes/manage_hostnames.ex:74-90`, `lib/alternera/proxy/reverse_site.ex:113-116`.
- **Facts:** `*.com`, single labels and IPv4 literals pass. There is no reserved list (the control plane's hostname, the node's addresses) and no cap on hostnames per site. The first tenant to claim a wildcard blocks every later claim under it.
- **Fix:** reject wildcards over a public suffix or with fewer than two labels; an operator reserved list; a per-site cap.

### REV-8. Disabling or deleting a site does not end established connections

- **Status:** fixed: the connections of a site that is no longer served are closed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** low-medium.
- **Verified:** traced once.
- **Where:** `lib/alternera/proxy/site_cache/refresh_change.ex:47-61`, `lib/alternera/proxy/connection_tracker.ex:307-322`, `h2_holder_codec.ex:1193-1195`.
- **Effect:** HTTP/1.1 keep-alive and WebSocket connections keep serving; an H2 client that omits `:authority` keeps being served. Tenant `disabled` does close them.
- **Fix:** tag connections with the site id and close on disable or delete; REV-3's per-request check covers HTTP/1.1.

### REV-9. Smaller items

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- An H2 `host` header that contradicts `:authority` is not removed on the H2→H2 path under `:preserve` (`h2_holder_codec.ex:5280`). Suspected.
- An IPv6-literal host with a transforming rule crashes `HttpUtils.parse_host_port/1` (`lib/alternera/proxy/http_utils.ex:146-157`); the rescue at `h1_pool_forwarder.ex:1601-1608` proceeds with all rules skipped. Traced once.

---

## HTTP/2

Client-side findings are reachable without authentication on the reverse door
and need an authenticated client on the forward door. Several are made
worse by conformance finding N5 (`MAX_CONCURRENT_STREAMS` advertised, not
enforced).

### H2-1. Zero-window client: response data buffered with no aggregate bound

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** high.
- **Verified:** traced twice.
- **Where:** `lib/alternera/proxy/streaming/h2_holder_codec.ex:118` and `:6236-6267` — the cap is 16 MiB per stream. The stream-budget claim is released when the response's END_STREAM is produced, while the queue is still held (`:6389-6395`, `:6413-6422`).
- **Attack:** `SETTINGS_INITIAL_WINDOW_SIZE=0`, many streams, no `WINDOW_UPDATE`, a `PING` under 30 s to defeat the idle timer. Held memory is streams × response size.
- **Fix:** a per-connection cap on `pending_send_bytes` and a deadline for a queue that makes no progress.

### H2-2. Zero-window client pins shared upstream resources

- **Status:** fixed, with a residual: see Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** high.
- **Verified:** bridge part traced twice; the cross-client effect on the holder path is suspected.
- **Where:** `lib/alternera/proxy/streaming/bridge/h2_to_h1_translator.ex:918-935` — `block_until_flow_resumed/0` has no timeout. Holder side: `lib/alternera/proxy/streaming/h2_connection_holder.ex:1556-1564`, `:472-505`.
- **Effect:** each stalled bridge stream holds one H1 pool worker (16 per key by default); sixteen of them make other visitors of the site get `pool_full`.
- **Fix:** a stall deadline on window-queued responses (reset the stream and abort the upstream side).

### H2-3. No limit on the decoded header list

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** high.
- **Verified:** traced twice.
- **Where:** `lib/alternera/proxy/streaming/h2_frame_router.ex:39`, `:275`, `:302` bound compressed bytes only (1 MiB). Nothing on the H2 path enforces a header-list size. `h2_holder_codec.ex:2393-2402` concatenates repeated names with `existing <> ", " <> v`, before `validate_request`.
- **Attack:** one header block holding a 4 KB literal and about a million one-byte index references to it expands to gigabytes. The same applies to a hostile origin's response headers, decoded in the shared holder.
- **Fix:** a decoded byte and count budget inside `H2HpackCodecPair.decode/2` on both hops; advertise `SETTINGS_MAX_HEADER_LIST_SIZE`.

### H2-4. No rapid-reset mitigation (CVE-2023-44487)

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** high.
- **Verified:** traced twice.
- **Where:** `h2_holder_codec.ex:2726-2785` handles `RST_STREAM` with no counter.
- **Effect:** each HEADERS + RST pair costs rule evaluation, a budget claim, an upstream HEADERS then RST on the shared holder, and a recorded row whose termination skips the recording rate limit. Concurrency never rises, so the stream budget does not react. The origin may `GOAWAY` the shared connection, resetting other clients' streams.
- **Fix:** count client resets per connection and answer `GOAWAY(ENHANCE_YOUR_CALM)` past a threshold.

### H2-5. Receive-side flow control is bookkeeping only

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** medium-high; needs a non-compliant peer.
- **Verified:** the missing checks traced once; growth rates suspected.
- **Where:** `lib/alternera/proxy/streaming/h2_flow_control.ex:168-236` subtracts and no caller checks for a negative window. DATA beyond the window is still forwarded (`h2_holder_codec.ex:3099`, `:3119`; `h2_connection_holder.ex:1546-1574`).
- **Fix:** `FLOW_CONTROL_ERROR` when a receive window goes negative, on both hops.

### H2-6. The dial target and the rule/recording identity can disagree

- **Status:** fixed: see Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** traced once.
- **Where:** rules and test matching run on the raw head (`h2_holder_codec.ex:959-978`, `:2181-2209`); the absolute-URI rewrite of `:path` happens later (`:3820-3823`, `:5052-5092`). On h2c, a first-stream `host` that differs from `:authority` is pinned as the dial target for the connection (`lib/alternera/proxy/http2_handler.ex:627-634`).
- **Effect:** an authenticated client sends `:authority: x.example` with `:path: http://other.example/…`. Rules for `x.example` fire, including header injection, and the stream is dialled to `other.example`. The recorded URL is built from the original pseudo-headers.
- **Fix:** resolve the effective target once, before rules, matching and recording; refuse a `host` that contradicts `:authority`.

### H2-7. Field names are not checked against the token grammar

- **Status:** fixed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium; a desync needs an upstream that tolerates whitespace before the colon.
- **Verified:** traced twice.
- **Where:** `lib/alternera/proxy/streaming/bridge/header_translator.ex:184-190` (lowercase only), `:278-286` (CR, LF, NUL and colon only), `:686-688` (serialised as `name: value`). Trailers: `:141-147`.
- **Effect:** a name such as `transfer-encoding ` with a trailing space passes and is written to the HTTP/1.1 upstream.
- **Fix:** require `H1Grammar.token?/1` on every non-pseudo name in `validate_request/1`, `validate_trailers/1` and both response translators.

### H2-8. Upstream `MAX_CONCURRENT_STREAMS=0` bypasses the holder cap

- **Status:** fixed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium; needs an origin the attacker controls.
- **Verified:** traced twice.
- **Where:** `h2_connection_holder.ex:981-983` keeps 0; `:490` evaluates `open / max`; the rescue at `:431-446` returns `{:spawn_new, false}`, skipping `max_holders`.
- **Effect:** every request dials a new upstream connection that idles for 30 s.
- **Fix:** treat `max == 0` as full without dividing; apply `max_holders` on the rescue path.

### H2-9. `CONTINUATION`: bytes are bounded, frame count and time are not

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** traced twice.
- **Where:** `h2_frame_router.ex:268-292` — a zero-length frame leaves the size unchanged and still nests the fragment list.
- **Fix:** cap frames per header block, or reject empty non-final ones; a deadline on an open header block.

### H2-10. Smaller items

- **Status:** fixed: see Remediation status. The description below is the behaviour at the reviewed commit.
- Streams deferred for body inspection hold no budget claim (`h2_holder_codec.ex:1403-1443`). Low-medium, traced once.
- The peer's `SETTINGS_HEADER_TABLE_SIZE` is applied to the encoder without a ceiling (`lib/alternera/proxy/streaming/h2_hpack_codec_pair.ex:143-147`). Low, traced once.
- An upstream `GOAWAY` is relayed, once per stream, to client connections that may carry streams for other origins (`h2_holder_codec.ex:5650-5690`). Low.
- Response HEADERS are never split to the peer's `MAX_FRAME_SIZE`. Low.
- Holder selection makes a synchronous call to every holder of the key on every acquire (`h2_connection_holder.ex:427-430`); a holder blocked in a send stalls them. Low.
- `parse_authority` accepts any integer port (`h2_holder_codec.ex:5349-5364`). Low.

---

## HTTP/1.1, pooling and WebSocket

### H1-1. Leftover bytes after a `Content-Length` response are kept and the connection is re-pooled

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** medium-high. Response-queue poisoning on a pooled upstream connection.
- **Verified:** traced twice.
- **Where:**
  - `lib/alternera/proxy/streaming/h1_connection.ex:1514-1541` with `forward_buffer_capped/5` at `:1687-1699` keeps the remainder in `recv_buffer` and never sets `discard?`.
  - `:388-390` — the `:none` mode ignores `recv_buffer`.
  - `:446-448` — `confirm_drain/1` looks at `drained?` and `discard?` only.
  - The chunked path (`:1586`) and `mark_response_bodyless/1` (`:437`) do discard on leftover, with a comment naming response smuggling.
  - The H2→H1 bridge shares the path (`bridge/h2_to_h1_translator.ex:887-893`).
- **Attack:** the upstream emits a second response in the same segment as a `Content-Length` response. The next request on that worker receives it. A hostile origin gains nothing over what it already controls; the case that matters is a client driving a header-injection bug in someone else's origin.
- **Fix:** `confirm_drain/1` returns `:discard` whenever `recv_buffer != <<>>`.

### H1-2. Upstream response heads are relayed with no field-line validation

- **Status:** fixed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** the proxy's parse behaviour traced once; client impact depends on the client.
- **Where:** `h1_connection.ex:1391-1425`, `:1450-1454`; `lib/alternera/proxy/streaming/http1_head.ex:71-78`. `Http1Head.invalid_field_line?/1` is applied to requests only. The status is `Integer.parse` of the second token (`:1414-1420`). With both `Transfer-Encoding` and `Content-Length`, the first frames and the second is still relayed (`:1472-1474`).
- **Effect:** a folded line (`X: a\r\n Transfer-Encoding: chunked`) is read by the proxy as its own header; a client that honours obs-fold frames by `Content-Length` instead.
- **Fix:** validate every response line the same way as request lines, require a three-digit status, answer 502 otherwise; drop `Content-Length` when `Transfer-Encoding` is present.

### H1-3. WebSocket message recording buffer has no watermark

- **Status:** fixed, with a per-tenant share. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium-high.
- **Verified:** traced once.
- **Where:** `lib/alternera/proxy/websocket_message_buffer.ex:71-74`, `:187-193`; `lib/alternera/proxy/websocket_recorder.ex:275-292`, `:740-791`. The only brake is the tenant rate limit, which is off by default.
- **Note:** `docs/design/WS_RECORDER_DROP_RETHINK.md` §L4 parks this watermark as "measure first". This is the adversarial case for building it.
- **Fix:** block the relay direction above a high-water mark, with a per-tenant share.

### H1-4. A request dressed as a WebSocket upgrade skips rules, mocks, spies and the stream budget

- **Status:** fixed: see Remediation status, which also says what was decided to leave. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** traced once (partly documented design).
- **Where:** `h1_pool_forwarder.ex:414-421` dispatches before the rule engine; `websocket_upgrade.ex:409-438` relays a non-101 head verbatim and records status and headers only.
- **Effect:** adding the four WebSocket handshake headers to a bodyless request bypasses the tenant's rules and mocks, and the response body is not recorded.
- **Fix:** run the rule engine and mock match before the handoff.

### H1-5. Outbound TLS handshake gate is node-global

- **Status:** fixed, with a residual. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** suspected (mechanism traced; impact needs a load test).
- **Where:** `h1_connection.ex:861-862` (48 slots), `:1079-1087` (slot held for the whole `:ssl.connect`).
- **Effect:** one tenant holding 48 handshakes against hosts that never answer makes every other tenant's new dials wait up to 20 s.
- **Fix:** a per-tenant share of slots, or a short handshake-progress timeout.

### H1-6. A WebSocket peer can switch frame recording off

- **Status:** fixed as a tenant option, off by default: see Remediation status. The description below is the behaviour at the reviewed commit, and with the option off.
- **Severity:** low-medium.
- **Verified:** traced once.
- **Where:** `lib/alternera/proxy/websocket_frame_recorder.ex:167-173`, `:213-220` (mask-bit mismatch), `:324-331` (inflate past 16 MiB); the relay keeps copying (`lib/alternera/proxy/streaming/websocket_relay.ex:209-219`). The session records `recording_stopped_reason`.
- **Fix:** a tenant option to close the session when recording stops.

### H1-7. Absolute-form detection is case-sensitive and http(s)-only

- **Status:** fixed on both doors: such a target is refused. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** low-medium.
- **Verified:** the proxy side traced once.
- **Where:** `h1_pool_forwarder.ex:2912`, `:2699-2705`, `:1255-1261`.
- **Effect:** `GET HTTP://A/x` with `Host: B` is routed, matched and recorded as host B, and origin B receives an absolute-form target.
- **Fix:** accept origin-form, `*` and case-insensitive http(s) absolute-form only.

### H1-8. Smaller items

- **Status:** fixed, with one item decided and left: see Remediation status. The description below is the behaviour at the reviewed commit.
- `body_inspect_max_bytes` and `body_match_max_bytes` have a minimum and no maximum (`lib/alternera/accounts/tenant.ex:830-852`). Suspected; depends on who may edit them.
- A pool process is spawned per host and port before the SSRF check, with no cap on keys (`lib/alternera/proxy/streaming/h1_connection_pool.ex:84-90`). Low.
- Response-rule transformations may change or remove framing headers while framing follows the original head (`lib/alternera/proxy/streaming/response_rule_transforms.ex:86-116`). Low, own tenant only.
- No `send_timeout` on upstream sockets (`h1_connection.ex:792-798`). Low.

---

## TLS and certificates

### TLS-1. One `CONNECT` with a non-UTF-8 host permanently breaks interception node-wide

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** high.
- **Verified:** traced twice. `String.to_charlist(<<0xff, ".a.b.c">>)` was run in isolation and raises `UnicodeConversionError`; the rest is a code trace.
- **Where:**
  - `lib/alternera/proxy/http_proxy_server.ex:2142-2172` — the request line is split on spaces; the target is returned as is.
  - `lib/alternera/proxy/connect.ex:195-231`, `:714-717` — the raw host goes to the certificate manager. The TLS leg does the same (`lib/alternera/proxy/secure_ingress.ex:1228-1245`, `:1565`).
  - `lib/alternera/ssl/certificate_manager.ex:419-427` → `:480` → `:1045` — `String.to_charlist(hostname)` runs inside `handle_call` with no `try`.
  - `:191-198` — the GenServer owns the named ETS table.
  - `:223-232` and `lib/alternera/application.ex:62` — it is started with a bare `start_link` from `Application.start/2`, outside the supervision tree.
  - OTP `application_master.erl` (`loop_it`) ignores exits from processes other than the top supervisor.
- **Attack:** an authenticated client of a tenant with an active CA sends `CONNECT \xff.a.b.c:443`. The manager crashes and is never restarted; its table dies with it. Every later intercepted `CONNECT`, on both legs and for all tenants, raises at `:ets.lookup` (`certificate_manager.ex:248`).
- **Fix:** supervise `CertificateManager` and keep its table alive across restarts; validate the `CONNECT` authority against a hostname grammar at both doors; guard the `handle_call` work.

### TLS-2. A passphrase-protected uploaded CA key can hang the certificate manager

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** suspected (missing validation and missing timeout are traced; the `openssl` prompt behaviour needs a runtime test).
- **Where:** `lib/alternera_web/live/tenant_show/certificates_tab.ex:443-480`, `:522-528` (the key is stored as uploaded); `certificate_manager.ex:1229-1240` (`System.cmd("openssl", …)` with no timeout, inside the singleton).
- **Fix:** decode and validate the uploaded key (unencrypted, matches the certificate, certificate is a CA); give every `openssl` call a timeout.

### TLS-3. Unbounded, serialised leaf minting from client-chosen hostnames

- **Status:** fixed; the mint still precedes the dial. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** traced once; rates are estimates.
- **Where:** `connect.ex:714-722` (the leaf is minted before any dial), `certificate_manager.ex:401-413` (one `GenServer.call`), `:1034-1038`, `:1107-1123` (four `openssl` spawns per leaf), `:242-256` (the cache key is the raw hostname, unbounded).
- **Effect:** a client looping `CONNECT` over unique hostnames delays other tenants' first-time hosts and leaves two files and a cache row per name until the CA is deleted.
- **Fix:** normalise names, cap leaves per tenant with pruning, rate-limit cold mints per tenant, mint outside the singleton.

### TLS-4. Internal `verify_none` clients fall through to a blind tunnel when the tenant has no usable CA

- **Status:** fixed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium; needs an on-path attacker.
- **Verified:** traced once.
- **Where:** `connect.ex:319-333` forces interception for `method: "internal"` because those clients skip verification; `:744-759` falls back to passthrough on any certificate error regardless of method. Clients: `lib/alternera/proxy/internal_http_client.ex:178-180`, `lib/alternera/proxy/replay_executor.ex:266`, `lib/alternera/testing/auth_token_fetcher.ex:199`, `lib/alternera/testing/probe_executor.ex:245`.
- **Effect:** a token fetch reaches the real upstream with verification off; a network attacker reads the client secret.
- **Fix:** refuse with 502 when the method is internal and no leaf is available.

### TLS-5. Custom-CA mode accepts a pinned leaf for any hostname

- **Status:** fixed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** traced once (OTP sources read, not executed).
- **Where:** `lib/alternera/ssl/certificate_verifier.ex:257-280`, `:383-402`, `:431-464`.
- **Mechanism:** when the peer's own certificate is the trust anchor, OTP validates an empty path and the `valid_peer` event, the only place the hostname is checked, never fires. Uploaded anchors are not checked for `CA:TRUE`.
- **Fix:** run `:public_key.pkix_verify_hostname/3` on the peer certificate when the anchor is the leaf; consider binding leaf pins to a host.

### TLS-6. "Extract certificate from host" dials any host and port with no SSRF guard

- **Status:** fixed; the error text is left as it is. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** traced once.
- **Where:** `lib/alternera_web/live/tenant_show/ssl_verification_tab.ex:128-149` (no role check), `lib/alternera/ssl/certificate_extractor.ex:68-77`, `:92-125`, `:463-473` (the error text distinguishes refused, timeout and TLS alert).
- **Fix:** `SsrfProtection.validate_connection/3` and `SelfLoopGuard` before the dial; require tenant admin; a generic failure message.

### TLS-7. Smaller items

- **Status:** fixed: see Remediation status. The description below is the behaviour at the reviewed commit.
- Tightening verification mode, the skip list or the custom CA does not retire pooled upstream connections (`h1_connection_pool.ex:76-77`, `h2_connection_holder.ex:382-386`). Low.
- CA generation runs `openssl` with a caller-chosen key size before the constraint is applied (`certificates_tab.ex:93-98`, `lib/alternera/ssl/certificate_helper.ex:57-78`). Low.
- Client-certificate fingerprints are globally unique with no proof of possession (`lib/alternera/ssl/proxy_client_certificate.ex:353`): a tenant can register a certificate another tenant just deleted, and the uniqueness error reveals registration. Low.
- Any authenticated client can offer ALPN `rpsr/1` and assert the recorded client address (`secure_ingress.ex:692-746`). IP allowlist checks still use the observed address. Low.
- A decrypted upstream client key sits in `certs_keys` (`certificate_verifier.ex:129-130`) and dial failures are logged with `inspect(reason)`. Suspected.
- A nil-tenant dial defaults to `verify_none` on H2 and WebSocket (`h2_connector.ex:540`, `websocket_upgrade.ex:1048`); no reachable nil-tenant dial was found. Suspected.
- Any socket error in the session-ticket setup switches resumption off for the listener until restart (`lib/alternera/proxy/secure_ingress/session_tickets.ex:266-274`). Suspected.
- The plain leg falls back to a blind tunnel after a failed inner handshake (`connect.ex:1057-1080`); the TLS leg deliberately does not. Suspected.
- The CA key file is written, then `chmod`ed, without locking the directory first (`certificate_manager.ex:603-612`). Hardening.

---

## Interception and recording

### REC-1. Brotli and zstd decompression is bounded by input, not output

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** high. Reachable by default from a hostile upstream.
- **Verified:** traced twice (found independently in two passes). The ratio was measured while fixing: under 16 KiB of `br` or `zstd` decoded to 32 MiB in one call. The `StreamingBodyCollector` caller turned out not to be reachable, since `Connect` never passes it a `content_encoding`; it is capped all the same.
- **Where:**
  - `lib/alternera/compression.ex:614-639` — the capped loop feeds 16 KiB input slices and checks the cap after each slice returns.
  - `:560-585` and `deps/brotli/src/brotli_decoder.erl:42-63` — the brotli decoder loops until the input is consumed and returns all output.
  - `:535-548`, `:590-598` and `deps/ezstd/src/ezstd.erl:157-172` — zstd allows 1000 × 128 KiB per frame segment.
  - Callers: `lib/alternera/proxy/streaming/recording.ex:366-388`, `:532-557` (response recording, default on); `lib/alternera/body_storage.ex:902-935` (request recording); `lib/alternera/proxy/streaming/inspection_buffer.ex:168-222` (body matching and spy assertions); `lib/alternera/streaming_body_collector.ex:271-294` (no cap per network chunk).
- **Fix:** bound output per call — stop taking brotli output once the budget is produced, cap zstd iterations to the budget — as `:zlib.safeInflate` already does in `websocket_frame_recorder.ex:412-434`.

### INT-1. XML parsing of traffic bodies reads local files and creates atoms

- **Status:** fixed, with a residual: see Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** high.
- **Verified:** parser options traced twice; the crash outcome is suspected.
- **Where:**
  - Display: `lib/alternera_web/xml_formatter.ex:28` and `:83` call `:xmerl_scan.string(charlist, quiet: true)`. `xml_content?/2` runs the scan on any body starting with `<?xml` or `<letter` (`:55-70`).
  - Matching: `lib/alternera/testing/condition_evaluator.ex:917-921` calls `SweetXml.parse/1`, whose default is `dtd: :all`.
  - xmerl: the default fetch maps an absolute path or `file:` URI to `{file, Path}` with no regular-file check (`xmerl_scan.erl`, `fetch_URI` and `path_locate`), and names become atoms.
- **Attack A:** a recorded body with `<!DOCTYPE r SYSTEM "/dev/zero">`. When a member expands the row, the LiveView process reads that path.
- **Attack B:** bodies full of unique tag names. The atom table is never collected; exhausting it aborts the VM.
- **Sound:** entity expansion is refused by xmerl's default `allow_entities = false` on OTP 27 and later.
- **Fix:** parse untrusted XML with a parser that neither fetches nor creates atoms, or at minimum pass `dtd: :none` and a `fetch_fun` that fetches nothing.

### INT-3. Replay sends masked values to a viewer-chosen URL

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** high. Masking bypass for a `log_viewer`.
- **Verified:** traced twice.
- **Where:** `lib/alternera_web/components/replay_modal.ex:335-360` (masked rows keep the recorded value server-side), `:638-680` (`send_replay`), `:988-995` (`effective_value/1`), `:1169-1197` (`outgoing_url/1` splices the real values onto the edited scheme, host and path), `:317-330` (a body with masked content is sent as recorded). Only the peek handler checks `MaskingAccess` (`:618`).
- **Attack:** open Replay on an exchange with a masked `Authorization`, cookie or query parameter, change the host to one's own server, send.
- **Fix:** for a viewer without `MaskingAccess.unmasked?/2`, drop masked rows and masked bodies unless overridden, or refuse a replay whose origin differs from the recorded one; consider gating replay on a role.

### INT-4. Import preview returns stored test data unmasked

- **Status:** fixed. The description below is the behaviour at the reviewed commit.
- **Severity:** high.
- **Verified:** the unauthorised read traced twice; the diff output traced once.
- **Where:** `lib/alternera_web/controllers/import_controller.ex:12` (tenant reach only), `lib/alternera/export_import/importer.ex:341-353` (`Ash.read(TestResource, authorize?: false, …)`), `:773-787` (`%{from: existing, to: imported}`).
- **Attack:** a `log_viewer` posts a YAML naming an existing test with different values to the import validate route in `update_existing` mode. The response's `from` values hold what `TestMasking` hides elsewhere.
- **Fix:** mask existing records under the actor's scope before diffing; require the write role for preview.

### INT-5. Test-control headers work for every client

- **Status:** fixed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium to high.
- **Verified:** the missing gate traced twice; not run on the reverse door.
- **Where:** `h1_pool_forwarder.ex:6503-6522` and `h2_holder_codec.ex:6662` call `AutoMockDispatch.dispatch/4`; `lib/alternera/testing/auto_mock_dispatch.ex:45-66` checks only the three tenant toggles, which default to on (`lib/alternera/accounts/tenant.ex:1333-1350`). The reverse ingress strips no `ALTERNERA-*` header.
- **Effect:** an anonymous client of a reverse site can create tests and body files without limit, delete tests with guessable ids (`lib/alternera/testing/auto_mock_creator.ex:371-411`), overwrite a mock's recorded response, and submit regexes that are compiled, matched with the default limit and cached with no eviction (`lib/alternera/regex_cache.ex:186-198`).
- **Fix:** ignore mutation headers on `direction: :reverse`; make them opt-in per client; do not cache client-supplied patterns.

### INT-6. Code execution through `compiler_options` on the test API

- **Status:** fixed, including the functional bug. The `exchange_json` item under "Same controller" is open. The description below is the behaviour at the reviewed commit.
- **Severity:** medium; critical wherever `test_mode_enabled` is on. It is off by default (`config/config.exs:106`).
- **Verified:** traced twice.
- **Where:** `lib/alternera_web/controllers/test_controller.ex:1135-1142` passes the JSON map through; `lib/alternera/routing_rules/rules_compiler.ex:188-190` returns a string-keyed value as is; `:164` interpolates it (`def record_execution?, do: #{record_execution}`); `:69` compiles.
- **Fix:** coerce to a boolean, never interpolate. This is the only raw interpolation of external data found in either compiler.
- **Same controller:** `exchange_json` (`:980-1020`) returns headers and bodies unmasked to a key of any role. Traced once.
- **Functional bug, same lines:** `false || Map.get(opts, "record_execution", true)` compiles an atom-keyed `record_execution: false` as `true`.

### INT-7. Auth-profile credentials reach roles below `tenant_admin`

- **Status:** fixed, with residuals: see Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** (b) and (c) traced once; (a) rests partly on `interception.adoc`.
- (a) `redact_credentials` is honoured by exchange recording only. A `developer` mock or spy on the token endpoint with a body assertion stores the fetch's body (`lib/alternera/testing/assertions/request_body_assertion.ex:161-166`, `lib/alternera/testing/test_executor.ex:1641-1654`).
- (b) Replay re-authorisation defaults on for any member when a profile matches (`replay_modal.ex:420-430`, `:488-497`), and the injected `Authorization` is recorded in clear unless the tenant masks it.
- (c) A profile binds a hostname only (`lib/alternera/testing/auth_host_matcher.ex:104-110`), so `http://` or another port on that host gets the token.
- **Fix:** redact in the test-execution recorder for `redact_credentials` requests; redact the injected header in the recording; require https and optionally a port on profiles; gate re-authorise on a role.

### INT-8. Import archive is inflated in memory before the size check

- **Status:** fixed, including a limit on what reaches the YAML parser: see Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** medium.
- **Verified:** zip path traced once; YAML alias expansion suspected.
- **Where:** `lib/alternera/export_import/archive.ex:117-143` — `:zip.unzip(zip_binary, [:memory])` runs first; the 100 MB and entry-count limits apply to the result.
- **Fix:** read sizes with `:zip.table/1` and extract entry by entry with a running budget.

### INT-9. Rule transformations can change framing or inject into the upstream request

- **Status:** fixed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** low to medium; the author and the affected traffic share a tenant.
- **Verified:** traced once.
- **Where:** `h1_pool_forwarder.ex:1697-1740` checks lowercase `content-length` and `transfer-encoding` only, while `lib/alternera/proxy/routing_rule_transformer.ex:306-334` inserts the authored casing. A `path` transformation's value goes unvalidated into the request line (`:1682`, `:1811-1822`).
- **Fix:** downcase keys before the framing check; reject control characters and space in the rebuilt target; validate names as tokens at write time.

### INT-10. The regex match limit covers `RegexCache.match?` only

- **Status:** fixed; masking fails closed. See Remediation status. The description below is the behaviour at the reviewed commit.
- **Severity:** low to medium.
- **Verified:** suspected.
- **Where:** `lib/alternera/regex_cache.ex:42`, `:131-133` sets the limit. These use the default: `condition_evaluator.ex:652`, `:694`, `:796`; the request-body and header assertions; `lib/alternera/body_patterns.ex:55-119`; `lib/alternera/routing_rules/transformer.ex:75-141`.
- **Suspected side effect:** `Regex.replace` treats a limit error as no match, so `BodyPatterns.substitute` would return the body unmasked or unredacted.
- **Fix:** one helper with `match_limit` and error reporting for every tenant- or client-authored pattern, failing closed for masking.

### INT-11. Smaller items

- **Status:** partly fixed: see Remediation status for which items. The description below is the behaviour at the reviewed commit.
- Node-initiated clients buffer the whole response with no size cap (`internal_http_client.ex:250-255`, `replay_executor.ex:291-295`). Low.
- Loaded compiled versions are never purged, and compile runs on the caller with no concurrency guard. Low.
- `CompiledModule` and `CompiledTestModule` `:create` accept `beam_bytecode` under a tenant role policy. No external route exposes it today; make it system-only.
- A `developer` can flip a variable's `is_secret` to false and read it (`lib/alternera/testing/variable.ex`). Confirm whether that is intended.
- The recording rate limit bounds recording, not traffic: a client can exhaust a window and then send unrecorded. By design; noted for tenants that rely on recording as an audit trail.


## Follow-up: the 2026 library advisories

**Date:** 2026-10-05. **Base:** `main` at `f25f549a8`, after this review's
fixes merged.

The 2026 advisories of the libraries the proxy and its web application are
built on were checked one class at a time against the code that does the
same job here: Mint (HTTP/1 and HTTP/2 client parsing), Bandit (HTTP/1,
HTTP/2 and WebSocket serving), Thousand Island (acceptors), hpax, websock
and websock_adapter, Absinthe and ash_graphql, ash_json_api and Ash,
ash_authentication, Phoenix and LiveView, Ecto and Postgrex. Every library is
at or past its last fix version except Mint, which was on 1.10.1 (fixed:
DEP-1). The findings below are what the same classes found in this code. Each
fix landed with a test that failed before it. DEC-1 to DEC-4 were questions
of policy rather than defects, and were settled before they were fixed.

| ID | Status | Finding and fix |
|---|---|---|
| DEP-1 | **FIXED** | Mint 1.10.1 lacked the three fixes of 1.11.0 (decoded header-list size, frame size checked before buffering, `chunked` as the final coding). Mint carries no proxied traffic, only replay, probes, auth-profile token fetches and Req calls. Upgraded to 1.11.0. |
| DEP-2 | **FIXED** | GraphQL was mounted with no resources (`domains: []`) and no authentication: `/gql`, the GraphiQL playground and the `/ws/gql` socket, with no token or complexity limit on what Absinthe parses. Removed with its supervisor children and four dependencies. |
| H1-9 | **FIXED** | The request method was never held to the token grammar; the line is split on SP only, so a tab or a bare CR stayed inside the method. At the reverse door `GET\t/a\tHTTP/1.1 /b HTTP/1.1` was routed by `:erlang.decode_packet` as `/a` and matched, recorded and forwarded as `/b`. `H1PoolForwarder.validate_request_line_syntax/3` requires `H1Grammar.token?/1`; both doors run it. Pinned by `h1_pool_forwarder_test.exs` and `reverse_proxy_h1_test.exs`. |
| H1-10 | **FIXED** | `Content-Length` and the chunk size had no upper bound and are forwarded as written; a next hop with an unchecked 64-bit parse reads `2^64 + 5` as 5. Both are refused above 2^63 - 1 (`H1Grammar.within_framing_length/1`; at most 19 decimal or 16 hex digits). Pinned by `h1_grammar_test.exs` and `h1_chunked_decoder_test.exs`. |
| H1-11 | **FIXED** | The 64 KiB cap on an upstream response head was measured only while its end was missing, so a head that completed in the read that crossed the cap was accepted. `H1Connection.do_read_headers/3` checks a complete head too. Pinned by `h1_connection_test.exs`. |
| H1-12 | **FIXED, with a residual** | The WebSocket recorder inflated a `permessage-deflate` chunk's whole output (up to the 16 MiB ceiling) before the 64 KiB capture took a slice of it, and the slice kept all of it in memory until the message ended: about 16 MiB per direction per session for 16 KiB on the wire. Output now goes to the tee slice by slice, and `BodyTee` keeps a copy of any slice of a larger binary. Pinned by `body_tee_test.exs`. **Residual:** the 16 MiB inflate ceiling is per message, so a peer can still spend that much inflate CPU on every message; the shared zlib context has to see every message, so recording cannot skip one. |
| H2-11 | **FIXED** | The upstream connector did not advertise `SETTINGS_ENABLE_PUSH = 0`; every `PUSH_PROMISE` was refused but still cost an HPACK decode and a `RST_STREAM`. Pinned by `h2_connector_test.exs`. |
| H2-12 | **FIXED** | H2-1's stall deadline counted any byte as progress, so a client sending `WINDOW_UPDATE(+1)` inside each `send_stall_ms` kept a window-queued response, and the HTTP/1.1 pool worker behind it, indefinitely; 16 such streams filled an upstream's pool. Progress is now 16 KiB sent or the queue emptying (`@min_send_progress_bytes`). Pinned by `h2_holder_codec_send_stall_test.exs`. |
| H2-13 | **FIXED** | `HeaderTranslator.validate_request/1` ran only when an upstream stream opened, so the rules, the mock match and the recording read a malformed request first, and one a mock answered was never checked. It now runs when the stream arrives (after the target is resolved) as well. It also refuses a field value with leading or trailing SP/HTAB (RFC 9113 §8.2.1) or a control character other than HTAB, a `:path` with a control character or a tab, and a `:scheme` outside the URI scheme grammar. Request trailers are held to the same value rules, and the holder path drops the fields a trailer section may not carry, as the bridge does. Pinned by `header_translator_test.exs` and `h2_holder_codec_malformed_request_test.exs`. Not run: h2spec. |
| REV-10 | **FIXED** | The reverse door matched rules on, and recorded, the scheme the client wrote: the absolute-form target's on HTTP/1.1, `:scheme` on HTTP/2. `GET https://site/x` over the plaintext listener skipped rules written for plaintext requests. The reverse door now uses the listener's scheme (`H1PoolForwarder.pin_reverse_scheme/2`, `H2HolderCodec.pin_reverse_scheme/2`); the forward door keeps the request form's. Pinned by `reverse_proxy_h1_test.exs` and `reverse_proxy_h2_test.exs`. |
| ADM-1 | **FIXED** | A forward handshake token was leaked whenever `request_admission/2`'s 1 s call timed out: the server still admitted the queued request later, for an `AcceptWorker` that never hands it on and never dies, so the token stayed taken until a restart. The caller now sends its deadline and the server refuses a request it reaches after it (100 ms earlier than the caller's timeout). Pinned by `connection_admission_monitor_test.exs`. |
| ADM-2 | **FIXED** | The per-IP and per-tenant counts were incremented, then the holder was recorded after a 5 s call for a monitor; when that call timed out the record was skipped and neither release path could give the count back, so an address drifted towards its 503 and a tenant towards its quota. The rows are written at once and the monitor follows by cast (`register_ip_pid/2`, `register_tenant_pid/2`). Pinned by the same file. |
| ADM-3 | **FIXED, with residuals** | `econnaborted` from `accept` waited 100 ms like a listener error, so a burst of client resets parked every acceptor. It is retried at once at both doors. Not changed, see the end of this section: the forward acceptors stop accepting at `max_connections` rather than refusing; the reverse listener's backlog is 128 by code. |
| API-1 | **FIXED** | `AshJsonApiRouter` read the tenant from the path with a lower-case-only pattern. An upper-case hex digit left the request with no tenant, so the tenant-access check (API-key pinning, disabled memberships) and the disabled-tenant check were skipped while Ash cast the id and served the route: a key could read and write another tenant's clients, notifications and client certificates, and write routing rules, variables, environments and reverse sites, wherever its user had any membership row. The id is now cast from `path_info`, used in canonical form, and a segment that is not a UUID is 400. Pinned by `json_api/disabled_tenant_test.exs`. |
| API-2 | **FIXED** | `GET /tenants` and `GET /users/search` carry no tenant in the path and so never met API-key pinning: a key pinned to one tenant listed every tenant of its user and their members. `Preparations.ScopeToPinnedKeyTenant` narrows both. Pinned by `json_api/pinned_key_tenantless_routes_test.exs`. |
| API-3 | **FIXED** | Tests took a client `filter` and `sort` on their stored values, which are masked only after the read: a reader who sees them masked could learn a secret from which rows matched. ash_json_api 1.7.1 also reads the resource-level `derive_sort?` under the wrong key, so `derive_sort? false` on the seven traffic resources had never taken effect. `Test` sets both, and every index route of a resource that turns sorting off sets it at route level. Pinned by `json_api/traffic_masking_test.exs` and `json_api/derive_sort_routes_test.exs`. |
| API-4 | **FIXED** | Several write policies trusted only the caller: `UserTenantMembership :create` was `actor_present()` (anyone could make themselves a tenant admin of any tenant through Ash; the members tab was the only gate); `TestExecution :create`/`:destroy` and the `HttpExchange`, `WebSocketMessage` and `RuleExecution` creates were `authorize_if always()`; `relay_client_address` was licence-gated in the UI only. Each now has the check it needs. Pinned by `user_tenant_membership_create_policy_test.exs`, `test_execution_write_policy_test.exs` and `client_relay_licence_test.exs`. |
| AUTH-1 | **FIXED** | The forced password change (`must_change_password`) applied to the browser only. The session token is readable in the signed cookie and works as a bearer token, so a temporary password could be used over `/api`, `/mcp` and the tenant API without ever being replaced. Those pipelines now answer 403. Pinned by `api_password_change_gate_test.exs`. |
| AUTH-2 | **FIXED, with a residual** | Password-reset requests were not limited: anyone who knew an address could have the installation mail it on demand. One request per address per minute (`SignInThrottle.reset_request/2`), counted whether or not the account exists. **Residual:** the mail is still sent in the request, so response time differs between known and unknown addresses. |
| AUTH-3 | **FIXED** | `CachedApiKeyAuth` kept every API key it had seen as written in a public ETS table, and a cached key went on working for up to a minute past its own expiry. Entries are keyed by a SHA-256 of the key and refused once the key has expired. Pinned by `plugs/cached_api_key_auth_bearer_jwt_test.exs`. |
| LV-1 | **FIXED** | An open LiveView kept the role, membership, unmask permission and super-admin status it mounted with: a demoted or removed admin could still drop partitions, delete body files, change settings or add themselves back. Changing any of them, disabling a tenant or changing what it masks now reloads the user's open pages (`Changes.BroadcastAccessChanged`, `LiveUserAuth`), the actor who made the change excepted. Every membership expression in a policy now also requires `disabled == false`, and the Storage and Settings tabs read the role again for their destructive events. Pinned by `live/access_changed_reload_test.exs` and `policies/disabled_membership_policy_test.exs`. |
| LV-2 | **FIXED** | The compiled mock and spy controls (`submit_compile`, `toggle_compiled_enabled`, `set_active_version`, `delete_version`) checked only the licence, and `TestsStorage` writes as the system actor: any member, a `log_viewer` included, could change which mocks answer live traffic. They now need the test-writing role, and the controls are left out for anyone else. Pinned by `live/tests_live_compiled_write_access_test.exs`. |
| LV-3 | **FIXED** | A scenario's webhook token, which runs the scenario with the tenant's auth-profile credentials, was readable by every member (editor, JSON:API, MCP). A field policy limits it to the roles that may run one, and the editor needs that role. Pinned by `testing/scenario_webhook_token_access_test.exs` and `live/scenarios_editor_url_test.exs`. |
| LV-4 | **FIXED** | Rule executions were read unmasked by the monitor's and search page's rule-execution dialog and the rules page's executions tab; their URLs carry the request's query. `Preparations.MaskExecutionUrls` masks a user's read. Pinned by `routing_rules/rule_execution_masking_test.exs`. |
| LV-5 | **FIXED** | The Connections tab took client names from a raw join, past `Client`'s read policy, so a `log_viewer` saw the roster. Names now come from the clients the viewer may read. Pinned by `proxy_monitor/connections_tab_client_name_test.exs`. |
| LV-6 | **FIXED** | The last tenant admin could demote themselves, leaving the tenant with nobody to manage it. Own demotion and own disabling are refused on the resource, for the members tab and MCP alike. Pinned by `user_tenant_membership_create_policy_test.exs`. |
| DEC-1 | **FIXED** | A tenant admin could re-enable a tenant a super admin had disabled: `disabled` was an ordinary `Tenant :update` field, and `PATCH /tenants/:id/basic` was documented as the way back. Only a super admin may now change it, through Ash (`changing_attributes([:disabled])` is forbidden past the bypasses), MCP's `update_tenant_basic` and `PUT /api/system/tenants/:id`; restoring a tenant version leaves the flag alone. Pinned by `json_api/disabled_tenant_test.exs`, `mcp/settings_tools_test.exs`, `system_controller_update_tenant_licensing_test.exs` and `live/version_history_test.exs`. |
| DEC-2 | **FIXED, with a residual** | `TOKEN_SIGNING_SECRET` was checked for presence only. A blank one now stops a production boot; one shorter than 32 bytes logs a warning and raises the installation notification `system:token_signing_secret:short` (`Accounts.SigningSecretCheck`). **Residual:** a short secret still boots; refusing it is announced for a later release, so installations running with one get a release to rotate. Pinned by `accounts/signing_secret_check_test.exs`. |
| DEC-3 | **FIXED, with a residual** | The session cookie was signed but not encrypted, so the session token in it could be read and used as a bearer token; it had no `max_age` and no `secure` flag. It is now encrypted, lasts 14 days and is `secure` in production (`:secure_session_cookie`). Sign-out was already `DELETE /sign-out` (the `GET` is a confirmation page). **Residual:** signing out does not close the user's other open pages. Pinned by `session_cookie_test.exs`. |
| DEC-4 | **FIXED** | The CSP allowed `'unsafe-inline'` and `'unsafe-eval'` scripts and any `ws:`/`wss:` origin, so it was no backstop against injected script. `PutCspHeaders` now draws a nonce per request and allows neither: the root layout's two inline scripts and LiveDashboard's and the Oban dashboard's carry the nonce; the inline `onclick` handlers became `JS` commands, a form and a listener; Alpine runs on its CSP build (`@alpinejs/csp` 3.14.9), so every directive is a dotted path and the rest moved into the components; `connect-src` is `'self'`. Pinned by `security/csp_headers_test.exs` (which also refuses a new inline handler or a non-path Alpine expression) and `live/tenant_show/clients_tab_ip_claim_test.exs`. |

**Checked, not changed:** the Observatory's triggers are open to every user by
design (decision 027), and installation-wide node metrics are shown to every
member by design. LiveView's own frame limit is websock_adapter's 10 MB default.
The forward acceptors stop calling `accept` at `max_connections` rather than
refusing, the reverse listener's backlog is 128 by code, and a node started
with `DISABLE_PROXY_SERVER=true` has no connection tracking for the reverse
door.

---

## Checked and found sound

- **Tenant isolation of upstream connections.** H1 pool and H2 holder keys carry tenant, host, `reverse_trusted?`, client-certificate fingerprint and generation (`h1_connection_pool.ex:75-77`, `h2_connection_holder.ex:382-386`); the fingerprint is re-checked at dial. An upstream cannot address another client's stream.
- **Upstream verification.** `verify_peer` by default with system roots and hostname match; the verified name is the dialled name; only tenant mode or the tenant skip list switch it off; there is no global flag; a failed handshake closes and answers 502 (`certificate_verifier.ex:147-225`).
- **Internal tokens.** 32 random bytes, private ETS table, single use, 30 s lifetime, honoured from loopback only (`internal_auth.ex`, `authenticator.ex:384-440`).
- **Basic-auth cache.** Every cached hit re-reads the client's and tenant's status, so revocation is immediate; usernames are globally unique.
- **Client-certificate authentication.** Fingerprint pin with proof of possession from the handshake; a presented but unmatched certificate is refused, never downgraded; session resumption re-runs identity resolution; early data is off.
- **Leaf signing.** Only the authenticated tenant's active CA signs; the cache key includes the tenant; a nil tenant is refused; the test id on `CONNECT` is tenant-scoped.
- **Reverse door routing.** No default certificate; the first request's `Host` must match the SNI-pinned site; each H2 stream's `:authority` must resolve to the pinned site; hostname uniqueness and overlap are enforced globally; the dial target is never client-derived (outside REV-1).
- **HTTP/2 framing.** Frame size, `SETTINGS` ranges, `WINDOW_UPDATE` overflow and zero increment, `PUSH_PROMISE`, pseudo-header validation, content-length against DATA, HPACK decoder table size.
- **HTTP/1.1 pooling otherwise.** Leftover after a chunked terminator, HEAD/204/304 with bytes, 101, close-delimited responses, errors, timeouts and aborted clients all drop the worker; response heads are capped at 64 KiB; interim responses at 8.
- **Code generation.** Tenant data enters generated source through `inspect/2` literals only (apart from INT-6); no `binary_to_term`, `Code.eval_*` or EEx on tenant data.
- **Files.** Body paths are UUID-cast and confined to the storage root; import writes no archive entry names to disk; export applies masking by scope.
- **Proxy credentials.** `proxy-authorization` and `proxy-connection` are stripped before forwarding and before recording.

## Not covered

- Any runtime confirmation.
- Masking per tool in MCP and JSON:API read actions beyond the follow-up above; the body download controller.
- `h1_to_h2_translator.ex` beyond response events and framing; mock serving and spy paths in the H2 codec; `PathSelector`; `BridgePolicy`.
- The reverse door on a node started with `DISABLE_PROXY_SERVER=true`.
- `server_certificate_validation.ex`, `x509.ex`, the CA key migration and backfill modules, most of the endpoint certificate provisioner, the MCP certificate tools.
- `data_redactor.ex`, `exchange_buffer.ex`, `http_exchange_recorder.ex` internals; WebSocket message masking; symlinks inside the storage root.
- The web application in general.

## Suggested order

1. **REV-1, TLS-1, H1-1** — done.
2. **REC-1, INT-1** — done. INT-1 leaves a residual, described under Remediation status.
3. **H2-1 to H2-4** — done. H2-2 leaves a residual, described under Remediation status.
4. **INT-3, INT-4, INT-5** — done.
5. **FWD-1, FWD-2, FWD-3, REV-2, REV-3** — done. FWD-1 and REV-2 leave residuals, described under Remediation status.
6. The remaining medium items, then the low ones. Done so far: TLS-2, TLS-3, TLS-4, TLS-6, H1-2, H1-3, H1-4, H1-5, H2-5, H2-6, H2-7, H2-8, H2-9, TLS-5, REV-5, REV-6, REV-7, H1-6, INT-7, INT-8, INT-9, INT-10, FWD-4, FWD-5, FWD-6, FWD-7, H1-7, REV-8, REV-9, H2-10, H1-8, TLS-7, and items of INT-11.

Each fix should land with a test that fails on `a900935ee`, and the matching
chapter of `docs/internals/` should be updated where the mechanism it
describes changes.
