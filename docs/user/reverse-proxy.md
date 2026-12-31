---
title: Reverse proxy
section: Tenant administration
order: 35
summary: Record inbound traffic by publishing a hostname that the proxy serves in front of an upstream, or answers itself with pipelines.
verified: "0.9.0"
---

The forward proxy records what your clients send out. The reverse
proxy records what comes in: a **site** claims a public hostname, the
proxy answers for it on two shared listeners and forwards each request
to the site's upstream — or, for a site with no upstream, lets its
pipelines answer every request. Everything the forward path does — recording,
pipelines, mocks, WebSocket relay — applies, and the exchanges are marked
with direction `reverse`.

The listeners are installation-wide and off by default. They open only
when the operator sets `ALTERNERA_REVERSE_PROXY_ENABLED=true` (ports
`ALTERNERA_REVERSE_PROXY_TLS_PORT`, default 8443, and `ALTERNERA_REVERSE_PROXY_HTTP_PORT`,
default 8080). Then three gates decide whether a site is served — the
installation flag, the tenant's switch and the site's own switch — and a
site failing any of them is indistinguishable from one that never existed. A
disabled tenant's sites are off the air the same way.

Behind a load balancer every connection comes from the balancer's address.
For the proxy to see each client's own, the balancer sends a PROXY protocol
v1 header on both ports and the operator sets
`ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL=true`
([running more than one instance](installing.md#running-more-than-one-instance)). Where this page
says a client's address, it is then the one in the header.

## Publishing the first site

The gates open in this order:

1. The operator sets `ALTERNERA_REVERSE_PROXY_ENABLED=true` and
   restarts: the listeners open only at boot.
2. On the tenant's
   [**Sites**](app:/tenants/{tenant}?tenants_tab=reverse_sites)
   section (under **Reverse proxy**) press **Enable Reverse Proxy**.
3. For HTTPS, add a [server certificate](#server-certificates) first —
   **Upload Certificate**, or **Generate from tenant CA** for internal
   clients — so the site can name it.
4. **New Site**: the hostnames clients will use, the upstream, and the
   certificate ([creating a site](#creating-a-site)).
5. Point DNS for the hostname at the proxy, or test before DNS moves:
   `curl --resolve api.example.com:8443:<proxy address> https://api.example.com:8443/`.
6. The exchange appears in the monitor's
   [HTTP](app:/monitor?monitor_tab=http) tab with the **IN** direction badge (**Inbound (reverse proxy)** in the
   expanded row).
   A `421`, or a cancelled handshake, means one of the gates or the
   hostname does not match; see [Sites](#sites).

## Sites

The tenant page's **Reverse proxy** group holds
[**Sites**](app:/tenants/{tenant}?tenants_tab=reverse_sites); its
**Clients** group holds
[**Clients**](app:/tenants/{tenant}?tenants_tab=clients),
[**Tokens**](app:/tenants/{tenant}?tenants_tab=tokens)
and [**Usage plans**](app:/tenants/{tenant}?tenants_tab=usage_plans);
clients and usage plans apply at the forward proxy port as well.
**Sites** starts with the tenant's **Reverse Proxy** switch: an
**Enabled** or **Disabled** pill, **Using n of m sites** against the
tenant's `max_reverse_sites` (default 10), and **Enable Reverse Proxy**
/ **Disable Reverse Proxy**. Enabling turns on `reverse_proxy_enabled`,
the third gate. The cap is checked only when a site is created, so
lowering it under the current count keeps every existing site serving
and the line reads, say, **Using 12 of 5 sites**. The switch and the
cap follow the tenant record the page holds, so a save elsewhere on the tenant page shows
here at once; a change made over the API or by another user shows after
a reload. Below it, **Reverse Sites** lists the sites with **Name**,
**Hostnames**, **Upstream** (`scheme://host:port`, or **No upstream
(pipelines answer)**), **Certificate**
(**None**, the certificate's name, or **Unknown certificate**),
**Key exchange** (the site's own [client key
exchange](#client-key-exchange) setting, **Tenant** when it follows the
tenant, or **Plain HTTP**) and **Enabled**, oldest first, ten per page, with actions to **Disable** or
**Enable**, **Edit**, **Refused clients** (the clients a
[usage plan](usage-plans.md) refused most there in the last hour) and
**Delete**, which asks for confirmation. Writes
need the `tenant_admin` role on the tenant you are switched to.

### The site editor

**New Site** and **Edit** open the site in a
[Workbench](workbench.md) tab, beside whatever else
is open there. The top line holds the name and, for a saved site, a
**Served** switch that takes it on or off the air at once. Below it the
sections, listed on the left for jumping to one: **Hostnames**,
**Upstream**, **TLS**, **Headers**, **Environment** (with **Accept draft
calls**), **Sign-in** and **Delete**. The fields are the ones in the table below, under shorter
labels (**Scheme**, **Host**, **Port**, **Host header**, **No upstream:
pipelines answer every request**); a new site's
**Serve it once created** is the table's **Enabled**. **Save** in the
footer writes them together and **Discard** puts them back; **Close**
with unsaved changes asks "Discard your unsaved changes?" first. The
notes that point to server certificates, trusted issuers and usage plans
link to the page that holds them.

### Creating a site

**New Site** takes:

| Field                   | Meaning                                                              |
|-------------------------|----------------------------------------------------------------------|
| **Name**                | Display name, up to 255 characters                                   |
| **Hostnames**           | One per line; see below                                              |
| **No upstream — pipelines answer every request** | Off by default. Checked, the site has no upstream and the three upstream fields and the host header policy are hidden; see [a site with no upstream](#a-site-with-no-upstream) |
| **Upstream Scheme**, **Upstream Host**, **Upstream Port** | Where requests go, e.g. `https` / `app.internal.example.com` / `8443`; `http` is the default scheme |
| **Host Header Policy**  | **Preserve inbound Host header** (the default) or **Rewrite Host to upstream host** |
| **Server Certificate**  | The certificate presented on the TLS listener; **None (plain HTTP only)** limits the site to port 8080 |
| **Forward headers**     | Send `X-Forwarded-For`, `X-Forwarded-Proto` and `X-Forwarded-Host` upstream, in place of what the client sent (on by default) |
| **Send traceparent**   | Start a trace for a request that reaches the upstream without a `traceparent`; see [trace and timing headers](#trace-and-timing-headers) (off by default) |
| **Send the correlation header** | Add the tenant's correlation header to a request that reaches the upstream without it; see [trace and timing headers](#trace-and-timing-headers) (off by default) |
| **Send X-Request-Start** | Tell the upstream when the request arrived at the proxy (off by default) |
| **Add Server-Timing**   | Add the proxy's timings to the upstream's responses (off by default) |
| **Max connections**     | Most client connections the site holds open at once, 1 or more; empty (the default) means no cap of the site's own |
| **Upstream HTTP/1.1 connections** | HTTP/1.1 connections the proxy keeps to the upstream for this site, 1 to 1024; empty (the default) means 64; see [connections to the upstream](#connections-to-the-upstream) |
| **Upstream HTTP/2 connections** | HTTP/2 connections the proxy opens to an upstream that speaks HTTP/2, 1 to 50; empty (the default) means the tenant's **Connections per host**; see [connections to the upstream](#connections-to-the-upstream) |
| **Client Certificate**  | **Off** (the default), **Optional** or **Required**: whether the TLS listener asks the site's clients for a certificate; see [client certificates](#client-certificates) |
| **Client CA bundle (PEM)** | The CA certificates a client certificate must chain to; needed unless **Client Certificate** is **Off** |
| **Environment**         | The environment the site's requests run in: [**Saved**](variables-and-auth-profiles.md#saved-and-live), which runs the pipelines as saved, before a release makes them live, or **None** (the default), what is live; where licensing covers [environments](variables-and-auth-profiles.md#environments), any of the tenant's but those on another installation. A signed-in client's own environment wins over it. The Sites list's **Environment** column shows it |
| **Enabled**             | The site's own switch, on by default                                 |

Rewriting sets the `Host` sent upstream to the upstream host, with the
port appended only when it is not the scheme's default. With forwarding
on, `X-Forwarded-For` is the client address the proxy observed,
`X-Forwarded-Proto` says which listener took the connection (`https` on
8443, `http` on 8080 — not the upstream scheme), and `X-Forwarded-Host`
carries the client's original `Host`. The upstream gets exactly one of
each: whatever the client sent under those names is replaced, an
`X-Forwarded-For` chain included, and a client's `Forwarded` and
`X-Real-IP` headers are removed, so the upstream can trust what it reads
there. So are the same names spelled with `_` or `.` for `-`
(`X_Forwarded_For`), which a server that turns headers into CGI-style
variables reads as the header itself. A pipeline cannot set these five headers on such a site.

The client's other forwarding headers are removed as well, before the
pipelines run: every other `X-Forwarded-…` header (`X-Forwarded-Prefix`,
`X-Forwarded-Port`), `X-Original-URL`, `X-Original-Host` and
`X-Rewrite-URL`. A pipeline step may set one, and the upstream then gets
the step's value. The recorded exchange keeps what the client sent: its
detail lists them under
[**Headers dropped by the site**](recording.md#exchange-detail), apart from
the request's own headers, also when the request was refused or answered
by a mock or a pipeline, so a client that sent `X-Original-URL: /admin`
can be found: the **Headers** filter of the monitor and of
[Search](search.md) matches them, and advanced search has a
**Dropped Headers** field for them alone. A header spelled with `_` or `.` is removed when the
request the upstream gets also has the same header spelled with `-`, so a
header a pipeline sets cannot be shadowed by the client's
`X_Authenticated_Client`; `Content_Length` and `Transfer_Encoding` are
always removed. That last rule holds with forwarding off too. Otherwise,
with forwarding off the proxy adds nothing and removes nothing; use that for
a site that sits behind another proxy whose `X-Forwarded-For` chain the
upstream needs. Recording always attributes the exchange to the address the
connection comes from, or the one the load balancer's PROXY protocol header
names, never to a header of the request.

#### Trace and timing headers

Three switches, each off by default, add headers that tie a site's
traffic to the proxy's recordings and timings. They apply to requests
that go to an upstream; an answer a pipeline gives is left alone. Like
the forwarded headers they are added after the pipelines run, and the
recording keeps the request as the pipelines left it and the response as
the upstream sent it, so none of them shows in the exchange's headers.

**Send traceparent** gives a request that reaches the upstream without a
`traceparent` header one in the W3C Trace Context format: the
exchange's trace ([traces](recording.md#traces)) and, as its parent, the
exchange's own id, flagged as sampled, since the proxy records the
exchange. A tracing library in the upstream then joins that trace, and
its logs carry the trace id the monitor's **Trace ID** filter takes. A
`traceparent` the client sent, or a pipeline step wrote, goes as it is;
the exchange already joined that trace.

**Send the correlation header** gives a request that reaches the upstream
without the tenant's **Correlation header**
([tenant settings](tenant-settings.md#recording)) one, holding the
exchange's id. An integration that passes the header on to its backends
then ties their calls to the request
([correlation IDs](recording.md#correlation-ids)), and the exchange shows
that id as its correlation ID. A value the client sent, or a pipeline step
wrote, goes as it is. The option does nothing while the tenant names no
correlation header.

**Send X-Request-Start** sends `X-Request-Start: t=` followed by the time
the request arrived at the proxy, in microseconds since the Unix epoch.
Application performance monitoring agents read it to show how long a
request queued before the application took it. Whatever the client sent
under that name is replaced.

**Add Server-Timing** adds a `Server-Timing` header to the responses the
upstream sends, which browser developer tools show in a request's timing
view:

| Metric               | Measures                                                       |
|----------------------|----------------------------------------------------------------|
| `alternera-total`    | From the request's arrival at the proxy to the response head   |
| `alternera-pipeline` | The request pipelines' evaluation                              |
| `alternera-upstream` | From sending the request to the upstream to its response head  |

A metric with nothing to measure is left out. A `Server-Timing` header
the upstream sent is kept; the proxy's comes as a field of its own after
it. The values describe how the proxy works and how long the upstream
took, so a site that serves the public may not want to show them. A
[Configuration step](pipelines.md#the-configuration-plugin) can
decide this per pipeline, in place of the site's switch: for example,
keep the switch off and turn the header on for an internal path.

#### Which upstreams a site may front

The **Upstream Host** is checked like a forward-proxy target. A name or
address in public address space needs nothing. A loopback, private or
otherwise reserved address is refused unless whoever runs the
installation has allow-listed that host (`SSRF_CONNECT_ALLOWLIST`, a
comma-separated list of the exact host strings, each optionally with
`:port` to allow that port only, read at boot, or, with
`multi_user`, the
[**Allowed upstream addresses**](admin-users-and-tenants.md#allowed-upstream-addresses)
page on Admin, which applies at once). A
link-local address, the cloud metadata address `169.254.169.254`
included, is always refused, allow-listed or not.

An upstream written as an address is checked when the site is saved:
"is a loopback, private or reserved address; the operator of this
installation has to allow it (SSRF_CONNECT_ALLOWLIST)" (with "Admin →
Allowed addresses, or" before the variable when the installation has `multi_user`),
or "is a
link-local or metadata address; a site cannot front it". A name is
checked each time the proxy connects to it, against the addresses it
resolves to at that moment, and a refused connection answers `502` with
"request blocked by SSRF protection". The monitor records it with the
reason **refused address** and names the host to allow;
[Blocked upstream addresses](blocked-upstream-addresses.md#why-the-proxy-refuses-these-addresses)
explains why these addresses are refused.

A site saved before this check existed keeps its upstream and can still
be edited, enabled and disabled, but its requests get that `502` until
the host is allow-listed. An installation that fronts a service on the
proxy's own host or on a private network therefore sets
`SSRF_CONNECT_ALLOWLIST` to those upstream hosts, written exactly as the
sites have them, and restarts, or adds them on Admin → Allowed addresses.

#### A site with no upstream

A site whose pipelines answer every request, an API built from
pipelines that call their backends themselves, has nothing to forward
to. Check **No upstream — pipelines answer every request** and the site
has no upstream at all. Its pipelines, mocks and tests answer requests
as on any site. A request that none of them answered gets the proxy's
own `404 Not Found`, with the plain-text body `Not Found`, and is never
sent anywhere. It is recorded with the termination **Proxy refused** and
the reason `no_upstream`, so the monitor's
[HTTP](app:/monitor?monitor_tab=http) tab, filtered on that outcome,
lists the paths no pipeline answers yet. Over HTTP/1.1 the connection
stays open for the client's next request; over HTTP/2 the other streams
carry on. No pipeline runs on that `404`, so On send does not add its
headers to it: a site that wants an API-shaped "not found", or its
correlation headers on a miss, keeps a low-priority catch-all pipeline
that answers it.

A pipeline that rewrites the host or URL to another host or port still
sends its request there, under the same rule as on any site
([which upstreams a site may front](#which-upstreams-a-site-may-front)).
Name the scheme in that rewrite (a **URL Rewrite** with the full URL);
a rewrite of the host alone is sent with the scheme of the listener the
request came in on. A rewrite that changes only the path is not a move,
and the request gets the `404`. A WebSocket handshake no pipeline
answered gets the `404` too. In the
[pipeline editor's preview](pipelines.md#previewing-against-the-recorded-exchange) the Upstream row of an
exchange of such a site reads **no upstream**, and the response shown is
that `404`.

**Edit** can remove a site's upstream or give an answer-only site one.
Over the MCP tools, `create_reverse_site` without `upstream_scheme`,
`upstream_host` and `upstream_port` creates a site with no upstream, and
`update_reverse_site` with `upstream_host: null` removes one; the site's
reply carries `answer_only`. The three upstream fields go together or not
at all: a partial upstream is refused with "give the upstream's scheme,
host and port together, or none of them for a site whose pipelines
answer every request".

### Asking clients to sign in

A site answers anyone who can reach it until it asks its clients to sign
in. **Sign-in** in the site's form does that:

- **Open**, the default: the site does not sign clients in, and whatever
  credential a request carries goes to the upstream untouched.
- **Optional**: a request without a credential goes on anonymous; one
  with a credential is signed in.
- **Required**: every request needs a credential that signs in.

**How clients sign in**, offered when the mode is not Open, picks one or
more methods; a credential of a method not ticked is not looked at, and
ticking the token method needs at least one issuer ticked under it. Each client is one of the site's
[clients](members-and-clients.md#signing-in-at-reverse-sites),
except a token subject the issuer lets in without one. The site says
what it accepts; the client says what it signs in with, under
[its methods](members-and-clients.md#authentication-methods): a key
of a client without **API key**, for instance, is refused like a revoked
one, and a client under **All** must prove here every method a reverse
site checks.

- **API key**: a client's [API key](members-and-clients.md#api-keys),
  sent as `Authorization: Bearer <key>`. **Key header** names another
  header to read it from instead, such as `api-key`; the site then reads
  the key from that header only. Only a value that starts with
  `alternera_ck_` counts as a key.
- **Existing client ID and secret**: a pair a client already has from
  another platform, [added to the client](members-and-clients.md#existing-client-ids-and-secrets).
  The site reads it from **Client ID header** and **Client secret header**
  (`client-id` and `client-secret` unless you name others), so a client
  sends the same request as before. A client ID alone counts as no
  credential; a secret alone, or either header sent twice, is refused.
- **Token from a trusted issuer (JWT or introspection)**: an access token
  from an identity provider the site trusts (see
  [Trusted issuers](#trusted-issuers)), sent as
  `Authorization: Bearer <token>`. Only a token whose issuer the site
  trusts counts; at a site that trusts an introspection issuer, any bearer
  token that is not a key counts.
- **Token from this tenant's token endpoint**: an access token a client
  got from the tenant's own [token endpoint](#tokens-from-the-tenant) for
  this site, sent as `Authorization: Bearer <token>`.
- **Client certificate**: a client's
  [access certificate](members-and-clients.md#access-certificates).
  The site then asks for a certificate when a client connects over TLS; a
  client that sends none still connects, and its requests are treated as
  carrying no credential. A request over plain HTTP carries none.
- **Client address**: the address the connection comes from, when it is
  one of a client's [reserved IP addresses](members-and-clients.md#allowing-a-client-by-ip-address)
  and that client signs in by address alone here (**IP address** ticked,
  under **Any**, or the only method a reverse site checks). Its rules
  are listed below.

**The upstream still checks them too**, under the existing client ID and
secret, is for the time an API is moving here and the old platform still
answers part of it:

- Both headers go on to the upstream as they came. Pipelines and
  recordings see them too: add the secret's header to the tenant's
  redacted headers to keep it out of recordings.
- An ID and secret no client has here is left to the upstream: under
  Optional the request goes on and the upstream judges it. A pair that is
  turned off, deleted, expired or not for this site is still refused.
  So is a pair of a deleted client, and a client's pair sent in a header
  that some servers read as the same one, such as `client_id` for
  `client-id`.
- On an installation with several nodes, a pair just added signs in at the
  other nodes within 30 seconds under Optional.
- Under Optional an unknown pair does not count towards the per-address
  block. Under Required it is refused, and does.
- A pipeline's response cache treats a request with an ID or a secret as an
  authorized one.

A pipeline with a [Client Group](pipelines.md#conditions) condition can
then refuse, for the API that has moved, every request that did not sign
in. Turn the switch off when the old platform answers nothing more: the
headers are then removed and an unknown pair gets `401`.

**Client address** differs from the other methods in what it reads:

- It counts only for a request that carries no `Authorization` header
  and no key, client ID or client secret header: a key or token names its client.
- A key or token that fails is refused rather than handed to whoever
  reserved the address.
- A header this site cannot read (`Bearer wrong`) gets `401` like any
  request without a credential.
- Under **All** the address is also how a client that needs **IP
  address** proves it next to a key.
- The site sees the address of the connection itself, never an
  `X-Forwarded-For` header, so behind a load balancer every client has
  the balancer's, unless the balancer sends
  [PROXY protocol](installing.md#running-more-than-one-instance) and the proxy reads it.
- Tick it only for clients whose own address the proxy sees, such as
  services on a private network; the form warns when it is ticked.

Under Optional, a bearer token that is neither a key nor a token of a
trusted issuer or of the tenant is meant for the upstream and goes there as it came. A
credential that is presented and does not sign in is refused, whatever
else the request carries, and so are two credentials of different
clients. At a site that reads the `Authorization` header, a request that
sends it twice is refused.

A credential signs in when it is valid (a key on and not past its expiry,
a token unexpired, signed by the issuer and for one of its audiences, a
certificate registered, on and within its validity), its client is
active and may sign in at this site, and the tenant is enabled. The
request then goes on without the header the key or token came in: no
pipeline, recording or upstream sees it. **Pass the token on to the
upstream**, under the trusted issuers' token method, keeps a token that signed in in its
`Authorization` header, for an upstream that checks the same token
itself; pipelines and the recording then see it as any `Authorization`
header, under the tenant's redaction settings. An API key and a token of
the tenant are never passed on. To tell an upstream who the client is without passing a credential,
use an [Pass client identity](plugin-pass_client_identity.md) step. Its pipelines see the client, so
a [Client Group](pipelines.md#conditions) condition matches the client's
groups, a pipeline's
[access settings](pipelines.md#who-may-run-a-pipeline) refuse a client
they do not name or that lacks a scope, and the exchange records **Auth
Method** (`api_key`, `client_secret`, `jwt`, `tenant_token`, `client_certificate` or
`client_address`) and the client.
A step's templates read the client as variables, and a script as
`req.client` (nil for an anonymous client):

| Variable | Value |
|---|---|
| `${client.id}` | The client's id; empty for a token subject mapped to none |
| `${client.name}` | The client's name, or the token's subject |
| `${client.method}` | How it signed in: `api_key`, `client_secret`, `jwt`, `tenant_token`, `client_certificate`, `client_address`, or the forward door's method |
| `${client.subject}` | The token's subject, for a client that signed in with a token |
| `${client.issuer}` | The `iss` of that token |
| `${client.groups}` | Its groups, joined with a comma |
| `${client.scopes}` | The token's scopes, joined with a comma |
| `${client.ref}` | One name per client: `client:<id>` for a client, whichever credential it signed in with, or `subject:<issuer id>:<subject>` for a token subject mapped to none |

A client signed in with a token of the tenant is its client, so
`${client.subject}` and `${client.issuer}` read empty for it.
`${client.ref}` is the one to count or cache by: two clients of one issuer
mapped to no client share no `${client.id}`, but each has a key of its
own. A subject longer than 500 bytes is shortened in the key to
`sha256:` and its digest.

Each reads empty when the client has no such value, and all of them for
an anonymous client. Nothing a client sends in a header can set them. A
pipeline on the forward door reads its client the same way.

A request that does not sign in gets `401 Unauthorized` before any
pipeline, mock or test sees it, with a `WWW-Authenticate` header naming
each method the site accepts (`Bearer realm="api"` for a key in
`Authorization` or a token, `ApiKey realm="api", header="api-key"` for a
site with its own key header, `ClientCertificate realm="api"`). It is
recorded with the termination **Proxy refused** and the reason
`unauthenticated`, without the key or token it carried, and never sent
anywhere. Over HTTP/1.1 the connection stays open after a `401` to a
request without a body, and closes after one with a body, which is never
read; over HTTP/2 the other streams carry on. Every request is signed in
on its own, so one connection can carry the requests of several clients;
a client certificate belongs to its connection, so it signs in each
request on it.

A key, token or certificate that is presented and does not sign in also
counts against the address it came from at this site, as a wrong password
does on the forward proxy port. After ten of them from one address the site
answers that address `429 Too Many Requests` for a minute, with a
`Retry-After` header saying how long is left, unless the request's key,
token or certificate signs in; the exchange is recorded as **Proxy
refused** with the reason `sign_in_blocked`. At a site with an
introspection provider a blocked address gets 429 whatever it presents. A
request that presents nothing does not count, and neither does one the
proxy could not check (its key could not be read, or a provider's keys
could not be fetched). Whoever runs the installation sets both numbers,
and each node counts on its own. Each site counts on its own too: a block
at one site leaves the address free at the others and on the forward proxy
port. The address is the one the connection comes from, so behind a load
balancer that sends no [PROXY protocol](installing.md#running-more-than-one-instance)
every client shares the balancer's: one client guessing keys
blocks the others that present nothing or a wrong key, while clients with
a good key go on. An IPv6 address is counted by itself and by its /64, where each
failing address counts once (until the /64's count starts over, after
a block of the /64 or a while after its first failure, when the addresses
still failing count again): a client that keeps failing blocks only
itself, and the whole /64 is blocked only once as many of its addresses
as the number above have failed, which stops a client that keeps
changing address.

A client with networks under [**Only from**](members-and-clients.md#limiting-where-a-client-may-call-from)
signs in only from them. A client whose credential signs in, by any
method, from an address outside them gets `403 Forbidden` before any
pipeline runs, recorded as **Proxy refused** with the reason
`source_not_allowed`. The credential was right, so this does not count
towards the per-address block. A token subject mapped to no client
has no networks to check.

The list shows a site that signs clients in with a **Sign-in: optional**
or **Sign-in: required** badge. Over the MCP tools the fields are `sign_in` (`open`,
`optional`, `required`), `sign_in_methods` (`api_key`, `client_secret`, `jwt`,
`tenant_token`, `client_certificate`, `client_address`), `api_key_header`, `client_id_header`,
`client_secret_header`, `upstream_checks_client_secret`, `trusted_issuer_ids` and
`pass_token_upstream` on `create_reverse_site` and `update_reverse_site`.

A change to a key, a token subject, a trusted issuer or a client
applies to the next request on the node that made it, and on the other
nodes within 30 seconds.

#### Trusted issuers

**Trusted issuers**, first on the
[**Tokens**](app:/tenants/{tenant}?tenants_tab=tokens)
section, are the identity providers
whose tokens your sites may accept. A site accepts the tokens of the
issuers its form ticks, at most 20 per site. **How tokens are checked** picks one of two
ways:

- **Key set (JWT)**: the token is a JWT the proxy checks on its own,
  against the provider's public keys. It costs the provider nothing per
  request, but a token the provider revokes keeps working until it
  expires.
- **Introspection**: the proxy asks the provider's introspection endpoint
  whether the token is active, and the provider's answer decides. The
  token may be any kind, not only a JWT, and a revoked one stops working
  within the cache time below.

An issuer has:

- **Name**: what the provider is, shown in lists and logs; required, at
  most 100 characters.
- **Issuer**: the token's `iss`, exactly as the provider writes it,
  often its URL with or without a trailing slash.
- **Key set URL (JWKS)**, for a key set issuer: where the provider publishes the public keys its
  tokens are signed with (a JSON Web Key Set, usually ending in
  `/.well-known/jwks.json` or named in its OpenID configuration as
  `jwks_uri`). It must be `https://`; `http://` is accepted only on the
  proxy's own machine.
- **Introspection URL**, for an introspection issuer: the provider's token
  introspection endpoint (often named in its OpenID configuration as
  `introspection_endpoint`), `https://` as above.
- **Auth profile**, for an introspection issuer: one of the tenant's
  [auth profiles](variables-and-auth-profiles.md#auth-profiles) with a client id, on
  [**Authorization**](app:/tenants/{tenant}?tenants_tab=authorization);
  the proxy sends its client id and secret to the endpoint. The provider
  must allow that client to introspect tokens.
- **Cache answers for (seconds)**, for an introspection issuer: how long
  the proxy reuses the provider's answer that a token is active before it
  asks again, 30 by default, at most 300; 0 asks on every request. It is
  also how long a token the provider revokes can still sign in. An answer
  is never kept past the token's own expiry, and an answer that a token is
  not active is kept for 5 seconds, so a client repeating a bad token does
  not reach the provider with every request.
- **Audiences**: the `aud` values a token must name one of: what the
  provider calls your API; at least one and at most 20. Never put an application's client id here: a
  provider gives the sign-in token it hands that application (its ID
  token) the client id as its audience, so that token would sign in too.
- **Subject claim**: the claim that names the client, `sub` by default.
  A token a service gets with its own client credentials often names it
  in `client_id` or `azp` instead.
- **Scope claim**: the claim the token's scopes are in, `scope` by
  default (a space-separated list); some providers use `scp`.
- **Groups claim**: the claim the groups of a client mapped to no
  client are read from, a list of names. Empty, the default, gives such a
  client no groups; a mapped client has its client's groups.
- **Sign in subjects mapped to no client**: off by default. A token signs in as
  the client its subject is [mapped to](members-and-clients.md#token-subjects),
  and a token mapped to no one is refused. Turned on, such a token signs
  in for that request without a client, named by its subject, with
  the groups the **Groups claim** lists in the token.

A token is accepted when it is signed with one of the provider's keys
(an RSA, elliptic-curve or Ed25519 signature; a token with no signature
or a shared-secret one is refused), it has an expiry that has not passed
and has started, with a minute's leeway for clocks apart, it names
one of the audiences, and it does not say it is another kind of token
than an access token (a `typ` of, say, `logout+jwt`, or `ID` in the
token's claims). The proxy sets no limit of its own on how long a
token lives: one that expires in a year signs in for a year, so keep the
provider's token lifetime short. The proxy fetches the key set through the tenant's
own outbound traffic, so it is recorded like any other request, and uses
it for ten minutes; a token signed with a key it does not know yet makes
it fetch the set again, at most twice a minute, which is how a provider's
new key is picked up. If the provider cannot be reached, the keys fetched
before stay in use for up to an hour after the last fetch that worked;
after that its tokens are refused until the provider answers again, so a
key it withdrew is not trusted for ever. While no keys are held, the set
is fetched again at most once every 5 seconds.

An introspection issuer is asked about a JWT whose `iss` is its issuer,
and, in turn with the site's other introspection issuers, about a token
that is no JWT, until one answers that it is active. Its answer is checked
as a token's claims are: the audience, the subject, an expiry that has not
passed when the answer has one, and an issuer, when the answer names one,
that is this one. The call goes through the tenant's own outbound traffic
and is recorded, without the token and the proxy's client secret. If the
provider cannot be reached or answers with an error, the request is
refused with 401 and the next one asks again: an answer kept from before
is not used past its time. After 5 such failures in a row the provider is
left alone for 5 seconds, and its tokens are refused without a call in
that time; and at most 20 calls to one provider are made at once, a token
past that being refused without a call.

Turning an issuer off stops its tokens signing anyone in; deleting it
also removes its token subjects. Over the MCP tools: `list_trusted_issuers`, `create_trusted_issuer`,
`update_trusted_issuer`, `delete_trusted_issuer`.

#### Tokens from the tenant

A client that should not send its API key with every request can trade
it for a short-lived access token at the tenant's token endpoint, an
OAuth 2.0 client credentials endpoint. **Token endpoint**, below the
trusted issuers on **Tokens**, shows its URL, `/oauth/<tenant id>/token` on the
proxy's web address, which clients must be able to reach. The client
posts a form:

```
POST /oauth/<tenant id>/token
Content-Type: application/x-www-form-urlencoded
Authorization: Basic <base64 of client_id:client_secret>

grant_type=client_credentials&scope=orders:read&resource=https://api.example.com
```

- `client_id` is the client's id and `client_secret` one of its
  [API keys](members-and-clients.md#api-keys), sent with HTTP Basic or
  as `client_id` and `client_secret` in the form, not both.
- `resource` is the URL of the site the token is for; a path on it makes
  no difference. Without it the token is for the only site the client
  may get one for, and the request is refused when there are several.
  A site qualifies when it is served, asks clients to sign in, ticks
  **Token from this tenant's token endpoint** and is one of the
  client's sites.
- `scope` lists the scopes wanted, separated by spaces. Each must be one
  of the client's **Token scopes**; without `scope` the token gets
  all of them.

The answer is `{"access_token": …, "token_type": "Bearer",
"expires_in": 600, "scope": …}`, never cached. A refusal is an OAuth
error: `401` with `invalid_client` for credentials that do not sign in,
`400` with `invalid_scope`, `invalid_target` (no site fits),
`unsupported_grant_type` or `invalid_request`, and `403` with
`access_denied` for a client whose
[**Only from**](members-and-clients.md#limiting-where-a-client-may-call-from)
networks do not hold the address it asks from, and `400` with
`unauthorized_client` for one whose client does not sign in with
**API key**. Failed client authentication
counts towards the same per-address block as failed proxy sign-ins; an
address outside the networks does not. A token is checked against the
networks again wherever it is used, so a token carried to another
network signs in nowhere.

The token is a JWT signed with the tenant's
[signing key](plugin-pass_client_identity.md), so an upstream can
verify it from the same key set, and names its type as an access token:
an `Alternera-Client` token is never taken for one. The keys are
kept under **Signing keys**, the third and last section of the
[**Tokens**](app:/tenants/{tenant}?tenants_tab=tokens)
section, below **Token endpoint**. It lives
**Token lifetime** seconds, 600 by default and between 60 and 3600, set
in the same section; a client asks again when it runs out. It signs in
only at the site it was minted for, and only while the API key it was
minted with still signs in there: turning the key off, deleting it,
turning the client off or taking the site from its list stops its
tokens within 30 seconds. Its scopes are those the client still has.
Over the MCP tools the lifetime is `access_token_lifetime_s` on
`update_tenant_reverse_proxy`, and the scopes `token_scopes` on
`create_client` and `update_client`.

### Accepting draft calls

**Accept draft calls**, off by default, lets a call at the site run a
request's draft instead of what is live. The caller names the draft with the
`Alternera-Draft` header and a token from the request's [Pipeline drafts
tab](work.md#calling-a-draft-from-outside). Only a tenant admin can switch
it on, signed in and not with an API key, since the draft's steps call the
real systems. A key can switch it off.

**A draft call needs a client that signs in.** Set the site's
[sign-in](#asking-clients-to-sign-in) to Optional or Required, and send the
client's key beside the draft token. With sign-in Open every draft call is
refused, and the form says so under the switch. With Optional, only calls that
sign in may name a draft.

The site's sign-in, allowed networks and usage plans apply to the call as to
any other, and so do the access settings of the pipelines and APIs that are
live, whatever the draft says. Checks that are steps of a pipeline, such as a
rate limit, are the draft's own. While the switch is off, a call with the header gets `403` and
nothing runs. An exported site does not carry the switch, so an import never
turns it on.

### Limiting how often each client calls

A [usage plan](usage-plans.md) gives the clients of a site a rate and a
quota of their own: give the site's signed-in or anonymous clients a plan
in the site's form, under the sign-in settings, and a client over its plan
is answered `429 Too Many Requests` before any pipeline sees the request.
The plans themselves are kept on the
[**Usage plans**](app:/tenants/{tenant}?tenants_tab=usage_plans) section.

### Editing, disabling and deleting a site

**Edit** opens the same form, in the [site editor](#the-site-editor);
**Disable** takes one site off the air without touching the others, and
**Delete** asks for confirmation.

A change to a site is live on the node that made it before the save
returns and on the other nodes within 30 seconds. An edit applies to new
connections: one that is already open keeps the upstream and the header
settings it resolved. Disabling or deleting a site closes the connections
that are open to it, WebSockets included, as does switching the tenant's
**Reverse Proxy** off.

#### Capping a site's connections

**Max connections** limits how many client connections one site holds
open at once, so a single busy or abused site cannot use up
the tenant's whole [connection quota](tenant-settings.md#connection-quota).
The count is per node: on an installation with several nodes each node
applies the cap to its own connections, and the site may hold that many
on every node. The tenant's quota still applies on top of the cap; a
connection must fit under both. Empty means the site has no cap of its
own, and a site that has one shows it under its hostnames in the list
("max 50 connections"). A client over the cap is refused: HTTP/1.1 gets `503`, and HTTP/2
gets a `GOAWAY` frame instead. Connections already open are not closed
when the cap is lowered; the cap applies to new connections. A value
below 1 is refused when you save, and the form says so. Emptying the box
on an edit removes the cap. Over the API and the MCP tools
(`create_reverse_site`, `update_reverse_site`) the field is
`max_concurrent_connections`; send null to clear it.

#### Connections to the upstream

Each site has a pool of HTTP/1.1 connections to its upstream, its own
and no other site's, even when two sites share an upstream. A
connection carries one request at a time, so **Upstream HTTP/1.1
connections** is how many requests the site sends its upstream at once. A request
beyond that waits for a connection to come free, up to the tenant's
[pool timeout](tenant-settings.md#connection-pool); one still waiting then is answered
`503`. Empty means 64. Raise it when the upstream can take more and
requests to it queue (the **HTTP/1.1 Pool Checkout** time on the
[**Metrics**](app:/monitor?monitor_tab=metrics) tab climbs); lower it
to keep a fragile upstream from being sent more than it can handle.
Connections are opened when requests need them, so a large value costs
nothing until traffic needs it. After a burst, though, the connections
it opened stay open while they are idle: until the upstream closes them,
until a request finds one idle longer than the tenant's
**Idle timeout** and replaces it, or until the site has had no request
for about a minute. Keep the value within what the upstream accepts
from one client.

A saved change applies to the next request, on connections that were
already open too; requests in flight finish on the connections they have. HTTP/2 clients count against the same
pool when the upstream speaks only HTTP/1.1. A request a pipeline sends
to another host uses the tenant's own pool for that host, sized by the
tenant's **Streaming pool size**. Over the API and the MCP tools the
field is `upstream_pool_size`; send null to go back to the default.

The site's clients share these connections. An upstream that signs in a
connection rather than a request (Windows authentication with NTLM, or
Negotiate when the server keeps the sign-in) would serve the next client
on it as the user who signed in, so a connection a request signed in that
way is closed after its response instead of going back to the pool. Each
such request costs a new connection, and NTLM, whose three steps must
share one connection, works only when the steps happen to get the same
one: put the site's own sign-in in front of such an upstream rather than
relying on it.

An upstream that speaks HTTP/2 is reached over HTTP/2 connections
instead, also the site's own. One connection carries many requests at
once, up to the number the upstream allows on it (often 100), and every
client of the site shares them: a new connection opens only when the
open ones are past the tenant's **Busy threshold**. **Upstream HTTP/2
connections** caps how many the site opens; at the cap, new requests
share the least-loaded connection, and when every one is full the
request is served over HTTP/1.1 instead, if the tenant's **Fall back to
HTTP/1.1** allows, or refused. Empty means the tenant's **Connections
per host** (20 by default). Lower it for an upstream that limits how
many connections one client opens; raise it for one that allows few
requests per connection. Over the API and the MCP tools the field is
`upstream_http2_connections`; send null to go back to the tenant's.

### How a request is served and refused

```mermaid
sequenceDiagram
    participant C as Client
    participant P as Reverse listener
    participant U as Upstream
    C->>P: TLS ClientHello, SNI api.example.com
    Note over P: match SNI to a site, present its certificate
    C->>P: GET /v1/items, Host: api.example.com
    Note over P: Host must resolve to the same site (else 421)
    P->>U: GET /v1/items + X-Forwarded-*
    U-->>P: 200 OK
    P-->>C: 200 OK
    Note over P: exchange recorded, direction reverse
```

The listener answers a request it will not forward with a status
rather than a tunnel: `421 Misdirected Request` when the `Host` names
an unknown site or a different site than the SNI selected, on the first
request of a connection and on every later one, or when the
request line names a foreign authority (the reverse listener is not an
open proxy); `405` for `CONNECT`; `400` for a request target that is
neither a path nor an `http://` or `https://` URL, and for a missing or invalid
`Host` or a malformed request; `431` for a request head over the size
limit; `408` when the head does not arrive within 30 seconds; `505` for
an HTTP version other than 1.x; `503` when the tenant's connection
quota is full; `502` when the upstream cannot be reached; `404` on a
[site with no upstream](#a-site-with-no-upstream) for a request no
pipeline answered. On the TLS
listener a ClientHello whose SNI matches no served site, or a site with
no certificate, gets the handshake cancelled — no certificate is ever
presented for a name the proxy does not serve. HTTP/2 is negotiated by
ALPN on the TLS listener; the plain listener speaks HTTP/1.1 only, and
serves a request that offers an `h2c` upgrade as an ordinary HTTP/1.1
request.

Pipelines and mocks see the request under the site's hostname, the
identity the client used, while the dial goes to the site's fixed
upstream. A pipeline that rewrites the host or URL wins over the site's
upstream, over HTTP/1.1 and HTTP/2 alike, under the same address rule
([which upstreams a site may front](#which-upstreams-a-site-may-front)).
A WebSocket always goes to the site's upstream: a pipeline
can change its handshake's headers and path, but never moves it. The
headers that [create tests from traffic](tests.md#creating-tests-with-headers)
do nothing on a site: its clients are whoever can reach it.

In the monitor's [HTTP](app:/monitor?monitor_tab=http) tab a
**Direction** filter (**Outbound (forward)** / **Inbound (reverse)**),
the **Dir** column and a **Reverse Site ID** row in the expanded
exchange appear whenever the installation has the listeners enabled.
The MCP tools are `list_reverse_sites`, `get_reverse_site`,
`create_reverse_site`, `update_reverse_site` (a `hostnames` value
replaces the whole set) and `delete_reverse_site`, plus
`update_tenant_reverse_proxy` for the switch and the cap, and
`list_server_certificates`, `get_server_certificate`,
`upload_server_certificate`, `generate_server_certificate` and
`delete_server_certificate` for the certificates; the JSON:API
routes live under `/tenants/:tenant_id/reverse-sites`, with
`/:id/enable` and `/:id/disable`.

## Hostnames

A site claims one or more hostnames, entered one per line. A hostname
is normalised to lowercase without a trailing dot and must be a valid
DNS name of at most 253 characters; a single leading `*.` label makes
it a wildcard, so `*.acme.example.com` is allowed and
`api.*.acme.example.com` is refused with "must be a plain hostname or
a single leading `*.` wildcard". A wildcard needs at least two labels
after the `*.`, so `*.example.com` is allowed and `*.com` is refused
with "a wildcard needs at least two labels after `*.`", and a site can
have at most 50 hostnames. Two kinds of name can never be claimed: an
address such as `192.0.2.1` ("an address is not a hostname"), and the
hostname this application's own pages are served on, or a wildcard that
covers it ("reserved"), since a site under that name would receive the
browser's session cookies for the application. A development build
served on `localhost`, with no `PHX_HOST` set, reserves nothing; an
installation whose `PHX_HOST` is `localhost` reserves it like any other
name.

Hostnames are claimed **globally**, across all tenants of the
installation. A second site — in any tenant — asking for a name that is
taken, for a literal already covered by another site's wildcard, or for
a wildcard that would cover another site's literal, is refused with
"hostname … is already in use"; the message never says which tenant
holds it. Editing a site replaces its whole hostname set.

Matching prefers an exact hostname over a wildcard, and among wildcards
the longest suffix. A wildcard covers every host below it, at any depth,
and never the apex, so `*.acme.example.com` catches
`api.acme.example.com` and `a.b.acme.example.com` but not
`acme.example.com`. On the TLS
listener the name comes from the SNI and the `Host` header must agree
with it; on the plain listener only the `Host` header routes.

## Server certificates

A site on the TLS listener needs a certificate to present, chosen by
the site's **Server Certificate** field — there is no matching of SNI
against certificate names. The
[**Server Certificates**](app:/tenants/{tenant}?tenants_tab=reverse_sites)
section below the sites, on the same page, lists them with **Name / Source** (**Uploaded**
or **Tenant CA**), **Subjects** (the CN and SANs, as a hint for
choosing), **Expires** with a badge (**Valid**, **Expires in N days**
under 30 days, **Expired**) and the first 16 characters of the
fingerprint with a copy button, oldest first, ten per page.

### Uploading or generating a server certificate

- **Upload Certificate** takes a **Name**, the **Certificate (PEM)**,
  an optional **Intermediate Chain (PEM, optional)** and the **Private
  Key (PEM)**. The key must match the leaf ("the provided key does not
  match the certificate's public key"), the leaf must not have expired
  ("certificate has already expired") and its validity must have
  started ("the certificate is not valid until <date> — upload it once
  it becomes valid"), since a stored certificate can be attached to a
  site at once. The chain only has to parse: it is sent to clients
  exactly as pasted, so put the intermediates in order, leaf's issuer
  first. The key is encrypted at rest and never shown again.
- **Generate from tenant CA** mints a P-256 certificate signed by the
  tenant's active CA for the **Subjects (DNS names)** you list, one per
  line, the first also becoming the common name (an empty list is
  refused with "at least one certificate subject is required"); valid
  for **Validity (days)** — 365 by default, capped at 398 (the longest
  lifetime major browsers and operating systems accept for a server
  certificate) and at the CA's remaining lifetime, and the confirmation names the expiry
  date that resulted. Without an active CA the button's tooltip says so
  and the dialog refuses with "tenant has no active certificate
  authority". Only clients that already trust the tenant CA accept the
  result, which makes it a fit for internal consumers and test rigs,
  not for the public internet.

### Client certificates

A site on the TLS listener can ask its clients for a certificate, for a
partner that authenticates with mutual TLS. **Client Certificate** on
the site decides:

- **Off** asks for none, as before.
- **Optional** asks, and lets a client that sends none through.
- **Required** refuses a client that sends none, in the handshake.

A certificate that is sent must chain to a CA in the site's **Client CA
bundle (PEM)**, be within its validity and be signed with a scheme the
listener accepts, SHA-1 excluded; otherwise the handshake fails in both
modes and no request is read. Put the root CAs in the bundle: a bundle
holding only an intermediate does not verify. Saving a mode other than
**Off** needs a server certificate ("a site asks for client
certificates only over TLS") and a bundle with at least one readable
certificate. The plain listener never asks: it does not serve a site
whose mode is **Required** at all (a request there gets 421, as for an
unknown name), and serves an **Optional** site with no certificate.

The verified certificate reaches the site's
[pipelines](pipelines.md) as variables, and as `req.client_cert` in a
script:

| Variable | Value |
|---|---|
| `${client_cert.subject}` | The subject, e.g. `O=Acme,CN=orders` |
| `${client_cert.common_name}` | The subject's CN |
| `${client_cert.sans}` | The DNS names, email addresses and URIs, joined with a comma |
| `${client_cert.issuer}` | The issuer, in the subject's form |
| `${client_cert.serial}` | The serial number, in decimal |
| `${client_cert.fingerprint}` | SHA-256 of the certificate, lowercase hex |
| `${client_cert.not_after}` | The end of its validity, ISO 8601 in UTC |

Each reads empty without a certificate, so with **Optional** a pipeline
tells the two apart with a [choice](pipelines.md) on
`${client_cert.fingerprint}`. Nothing a client sends in a header can set
these values. To tell the upstream who called, write one into a header
with a Rewrite step; to admit only some partners, compare the
fingerprint or the subject in a choice and answer 403 otherwise.
Revocation is not checked.

### Client key exchange

**Client key exchange** under the site's TLS settings decides whether
its clients must agree a [post-quantum key
exchange](certificates.md#post-quantum-key-exchange):

- **Tenant setting**, the default, follows the client side of the
  tenant's [**Key exchange**](app:/tenants/{tenant}?tenants_tab=key_exchange)
  section, named beside the choice, and changes with it.
- **Prefer post-quantum** accepts the hybrid from clients that offer it,
  and classical clients keep working, whatever the tenant requires.
- **Require post-quantum** refuses a client whose hello offers no hybrid
  group, or that cannot do TLS 1.3, before any certificate is sent. With
  **Report only: mark, do not refuse**, ticked when Require is chosen,
  every client gets through and a classical one is marked *would refuse*
  in the [Monitor](monitor-tabs.md#key-exchange).

A [host exception](certificates.md#exceptions-by-host) for the client
direction wins over the site's choice, and the site's choice wins over
the tenant's. **What applies** lists each of the site's hostnames with
the setting a client of that name gets and where it comes from: this
site, the tenant's setting, or the exception that wins. Under a
wildcard hostname (`*.example.com`) it also lists the exceptions for names
below it, which those names get instead of the site's. Below the list, the
editor counts the site's TLS client connections of the last 7 days,
the share that was post-quantum, and how many were marked *would refuse*
and from how many clients; a handshake that Require refused is not
recorded, so it is not counted. A site without a server certificate has
no key exchange, and the choice is shown disabled. A change applies to
the next handshake; connections already open keep theirs.

### Rotating a server certificate

Certificate material is immutable and a certificate in use by a site
cannot be deleted ("certificate is still referenced by a reverse site"):
to rotate, upload the new one, point the site at it, then delete the
old. The name can be changed through the JSON:API only. Passing the
expiry does not stop serving; the badge and an expiry notification,
which links to this page, are the warning. MCP:
`list_server_certificates`, `get_server_certificate`,
`upload_server_certificate`, `generate_server_certificate` (returns the
certificate's metadata, never key material), `delete_server_certificate`;
JSON:API under `/tenants/:tenant_id/server-certificates`, with
`POST …/generate`.

## Troubleshooting

| Symptom | What to check |
|---------|---------------|
| Connection refused on port 8443 or 8080 | The listeners open only at boot, and only when `ALTERNERA_REVERSE_PROXY_ENABLED=true` is set. Whoever runs the installation restarts it after changing it; the server log then carries one line per listener, `[ReverseProxy.Listener] tls listener bound on port 8443` and the same for `plain` on 8080. |
| The TLS handshake is cancelled and no certificate is presented | The SNI names no served site: a typo in the hostname, the site's own **Enabled** switch off, the tenant's **Reverse Proxy** switch off, the tenant disabled, or the site's **Server Certificate** set to **None**. Compare what the client sends with `openssl s_client -connect <proxy address>:8443 -servername api.example.com`. |
| `421 Misdirected Request` | The `Host` header names a different site than the SNI or the connection's first request selected (a client reusing one connection for several hostnames), names no served site, or the request line carries a foreign authority. Over HTTP/2 a request that names no host at all (neither `:authority` nor `Host`) gets it too. |
| `400 Bad Request` for a path | The path holds a dot segment (`/x/../admin`, also spelled `%2E%2E`, followed by `;…` or set off by an encoded `/`), a backslash, `%5C`, `%00` or a `#`. A pipeline matches the path as written and many servers resolve such a path into another one first, so the request is refused rather than let past a pipeline that guards the other path. Escaped letters, digits and `-._~` are fine: `/%7Euser` is passed on, and matched, as `/~user`. Only the reverse ports judge paths this way. |
| Every client is recorded with the load balancer's address | The balancer sends no PROXY protocol header, or `ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL` is not set; see [running more than one instance](installing.md#running-more-than-one-instance). |
| Every connection through the load balancer fails: a cancelled handshake on 8443, `400` on 8080 | The balancer sends a PROXY protocol header and `ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL` is not set. With it set, the header must be version 1: version 2 fails the same way. |
| `405` | The client sent `CONNECT`. The reverse ports are not forward-proxy ports; a client configured to use them as an HTTP proxy belongs on the forward proxy port. |
| `404 Not Found`, recorded as **Proxy refused** · `no_upstream` | The site has [no upstream](#a-site-with-no-upstream) and no pipeline, mock or test answered the request. Check the pipeline's host pattern and conditions against the request, or add a pipeline for the path. |
| `401 Unauthorized`, recorded as **Proxy refused** · `unauthenticated` | The site [asks clients to sign in](#asking-clients-to-sign-in) and the request carried no credential the site accepts, or one that does not sign in here: a key turned off or expired, a token expired, for another audience, signed by a key the provider does not publish, or of a subject mapped to no client, a certificate not registered, or a client that is inactive or may not sign in at this site. The server log names which. A key or token in `Authorization` must be sent as `Bearer <…>`; a site with a **Key header** reads keys only from that header. A token is looked at only when its issuer is ticked on the site. |
| `429 Too Many Requests`, recorded as **Proxy refused** · `sign_in_blocked` | The address sent [too many credentials that did not sign in](#asking-clients-to-sign-in) and is blocked; `Retry-After` says for how long. Fix the client's key or token and wait it out. When every client without a good key gets it at once, they reach the proxy through one address, such as a load balancer's, and one of them is sending a wrong key. |
| `429 Too Many Requests`, recorded as **Proxy refused** · `rate_limited` or `quota_exceeded` | The client is over its [usage plan](usage-plans.md)'s rate or has used its quota; `Retry-After` says when it may call again. Raise the plan, give the client another, or wait. Anonymous clients behind one load balancer share one count. |
| `508 Loop Detected`, recorded as **Proxy refused** · `loop_detected` | The request has been round the proxy 8 times: the site's upstream, or a service behind it, leads back to the proxy under its public name or address. Every request the proxy sends to an upstream carries `Alternera-Hops`, the number of times it has passed through. Point the upstream at the service itself. |
| `403 Forbidden`, "The Alternera-Draft header was not accepted. Nothing was run.", recorded as **Proxy refused** · `draft_not_accepted` | The call named a draft and was refused; the exchange in the monitor says why. Either the site does not [accept draft calls](#accepting-draft-calls), or the client did not sign in, or the token expired, was ended or was copied wrong. |
| `403 Forbidden` with error type `forbidden` | The pipeline the request picked has [access settings](pipelines.md#who-may-run-a-pipeline) that do not name the client: anonymous, or a client in none of its groups. Sign the client in with a key of a client it allows, or add the client or one of its groups. |
| `502` | The site's upstream could not be reached. The exchange is recorded, and its [termination](recording.md#terminated-exchanges) says why. |
| `502` with "request blocked by SSRF protection" | The upstream, or the target a pipeline rewrote the request to, resolves to a loopback, private, reserved or link-local address. See [which upstreams a site may front](#which-upstreams-a-site-may-front). |
| `503` | The tenant's [connection quota](tenant-settings.md#connection-quota) is full, or the site's own [connection cap](#capping-a-sites-connections) is. |
| A saved change has no effect | A change applies to new connections; a connection that is already open keeps the upstream and the header settings it resolved. Taking a hostname off the site is the exception: the next request on an open connection under that name gets `421`. Disabling or deleting the site closes its open connections. On an installation with several nodes the other nodes follow within 30 seconds. |

Every refusal is written to the server log with the client address and
the hostname it asked for, so a request that never shows in the
[monitor](app:/monitor?monitor_tab=http) can still be found there.
