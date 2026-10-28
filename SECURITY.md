# Security Policy

AlterneraProxy terminates TLS, records traffic in the clear and sits in the path
of other people's requests. Vulnerabilities in it matter more than in most
software, and reports are taken seriously.

## Reporting a vulnerability

Do not open a public issue. Use one of these channels instead:

- **GitHub private vulnerability reporting**: the "Report a vulnerability"
  button on the repository's Security tab.
- **Email**: info@10e.se.

Include what you can of: the affected component (forward proxy, reverse proxy,
secure ingress, web UI, JSON:API, MCP server, recording pipeline), the version
or commit, steps or a proof of concept, and the impact you believe it has. An
exchange recorded by a test instance is often the clearest reproduction.

You will get an acknowledgement within three business days and a first
assessment within ten. Fixes for confirmed issues ship as soon as they are
ready; the target for disclosure is 90 days from the report, sooner when the
fix is out, and later only by agreement with you. Credit is given in the fix
commit and release notes unless you prefer otherwise.

## Supported versions

Fixes land on `main`. There are no maintained release branches yet, so run the
latest commit on `main` or the latest tagged release, whichever is newer.

## Scope

In scope: anything that lets a party do more than the deployment's
configuration allows. Examples are a tenant reading another tenant's
exchanges, an unauthenticated route, a request that bypasses a routing rule or
masking, a way to read or write files outside the configured storage
directories, a request smuggling or desynchronisation between the proxy and an
upstream, a certificate validation bypass in the secure ingress or upstream
mTLS paths, and any way to crash or hang the proxy with a single connection.

Out of scope, because they are the product working as designed: recording of
HTTPS traffic in the clear once a client trusts the proxy's CA, storage of
request and response bodies on disk, and the licence key gates. Reports about
circumventing the licence key are a licensing matter, not a vulnerability.

## Past findings

Two documents record earlier security work and are worth reading before
reporting: [docs/SECURITY_AUDIT.md](docs/SECURITY_AUDIT.md), a dated audit
with its open items, and [docs/SOBELOW_TRIAGE.md](docs/SOBELOW_TRIAGE.md), the
triage of the static analysis findings that CI re-runs weekly. The test-mode
API that system and load tests use, and the layers that protect it, are
described in [docs/REMOTE_TESTING_SECURITY.md](docs/REMOTE_TESTING_SECURITY.md).
Dependency advisories are checked with `mix hex.audit`.
