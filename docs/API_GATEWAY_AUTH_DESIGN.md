# Who may call an API through the proxy

Design note, 2026-11-03. Status: steps 1 to 5 built (groups and the
`caller_group` condition; API keys and the reverse sites' sign-in policy;
access blocks on pipelines; JWTs of trusted issuers and client
certificates at the reverse door; the caller assertion, see "Order of
work"); step 6 in part (see there). Written against the code
at cc31da703.

## The goal

The proxy is turning into an API gateway. The forward door knows who is
calling; the reverse door does not. A reverse site answers anyone who reaches
it, and a pipeline can only gate on a header or `client_ip`, checked by hand.

We want three things:

- callers of a reverse site that sign in with the methods gateways offer
  today, including callers whose organisation runs no OAuth2 provider;
- one kind of caller at both doors;
- access rules per pipeline, which cannot be bypassed by a request that
  happens to match a different pipeline.

## Decisions

- **One client model for both doors.** `Accounts.ProxyUser` grows into the
  client: a principal with credentials of several types, groups, and a list of
  the doors and sites where it may sign in. There is no second resource for
  API consumers.
- **The built-in token endpoint waits.** API keys cover callers without an
  OAuth2 provider in the first version; the proxy issuing its own client
  credentials tokens comes later.
- **Pro for now.** Everything new is behind the licensing gate until we decide
  otherwise. The forward door's existing methods (password, IP, client
  certificate) stay where they are today: unifying the model takes nothing away
  from a Free install.

## What exists today

- `Proxy.Authenticator` signs forward callers in by `Proxy-Authorization`
  Basic or by source IP; `Proxy.SecureIngress` adds a client certificate
  through `SSL.ProxyClientCertStore`. `ProxyUser` holds `auth_methods`
  (`:password`, `:ip`, `:client_cert`) and `auth_match` (`:any`, `:all`).
- `ReverseProxy.Ingress` stamps `auth_info: %{method: :reverse_site, …}` with
  no `proxy_user_id`. The reverse listener requests no client certificate.
- Pipelines see the caller as `proxy_user_id` and nothing else. A `proxy_user`
  condition never matches reverse traffic.
- Outbound, the `Authorize` plugin injects a token from the tenant's auth
  profile (`Testing.AuthProfile`: OAuth2 client credentials, password, refresh
  token, static token) and renews it on a 401. This side needs nothing new.

## How other gateways do it

Every gateway separates who the caller is from what it presents: Kong's
Consumer and its credentials, Apigee's developer App, Azure API Management's
subscription, Gravitee's Application and plan. The identity drives access,
rate limits and analytics.

The methods, roughly in order of use:

- **JWT checked against the issuer's JWKS**: the usual choice when the caller
  already has an identity provider. RFC 9068 gives a standard set of claims
  (`iss`, `aud`, `sub`, `client_id`, `scope`).
- **API keys**: the usual choice for partner and third-party APIs; no
  identity provider needed.
- **mTLS**: B2B and finance.
- **Basic and HMAC**: legacy.

Kong, Tyk and Apigee also issue tokens themselves, and all of them steer
serious deployments to an external provider. None of the API management
products uses one model for forward proxy users and API consumers; only
service meshes (Istio with SPIFFE identities) come close.

## The client

A client belongs to a tenant and holds:

- **credentials**, each with a type: password, IP, client certificate (all
  existing), API key, external JWT subject (an issuer plus a `sub` or
  `client_id`);
- **groups**, plain names the tenant defines, for access rules;
- **where it may sign in**: the forward door, and a list of reverse sites (or
  all of them). A credential issued for the forward hop does not open an API,
  and the other way round.

API keys are stored hashed and carry a recognisable prefix (`alternera_`) so
a leaked one can be found by a secret scanner. Revoking one takes effect at
once on every node.

A JWT caller need not be created ahead of time: a site may accept any token
from a trusted issuer, and the caller then exists only for the request, with
its groups taken from a claim the site names.

## Signing in, per reverse site

A reverse site gets a sign-in policy:

- the methods it accepts: API key (from `Authorization: Bearer` or a header
  the site names), JWT from a list of trusted issuers, client certificate;
- whether anonymous callers are allowed. A new site allows them, as today, so
  nothing breaks; the editor says plainly that the site is open.

Sign-in runs at the door, before a pipeline is picked. A credential that is
presented and fails is refused with 401, never treated as anonymous, which is
the rule `SecureIngress` already follows for client certificates.

The credential the proxy consumed is removed from the request before it goes
upstream, unless the site says to pass it on (for an upstream that checks the
same token itself).

## The caller pipelines see

Both doors put the same caller into the exchange: client id (when there is
one), tenant, groups, scopes, claims, and the method it signed in with.
Conditions gain `caller.*` so the existing condition engine reads it; the
`proxy_user` condition becomes a `caller.id` condition.

## Access, per pipeline

A pipeline gets an access block: who may run it, by group, scope or client.

Pipelines are picked by host pattern, conditions and priority, so a check that
lives only inside a pipeline can be passed by a request that misses that
pipeline and lands on another one. To close that:

- a pipeline with an access block is still picked as today, and then refuses
  a caller it does not allow with 403;
- the request does not fall through to a lower-priority pipeline.

Checks on single records ("may this caller read order 42") stay in the
upstream, or in Script. A step that asks an external policy service (OPA,
Cedar, OpenFGA) with a decision cache is a later option.

## Calls through several layers

Current practice keeps two identities apart:

- each hop signs in as itself. The `Authorize` plugin and auth profiles
  already do this outbound;
- the original caller travels separately, as a short-lived signed assertion
  for that upstream, not as the token it came in with. A pipeline may add it
  as an `Alternera-Caller` header; the upstream checks it against the proxy's
  JWKS.

Passing the incoming token down every layer widens where it can be used and
invites a confused deputy, so it is opt-in (see "Signing in").

Inside the proxy, a Request step that calls another pipeline as a client
(`pipelines_may_act_as`) carries both: the actor is the pipeline's client,
the subject the original caller. The IETF transaction tokens draft and token
exchange (RFC 8693, its `act` claim) describe the same shape; we follow them
when they settle.

## Licensing

One licensed feature, working name `client_auth`, gates the new parts:
API keys and JWT credentials, groups, the sign-in policy on reverse sites,
access blocks on pipelines, and the caller assertion. The forward door's
password, IP and client certificate sign-in keep working without it.

## Order of work

1. Built: `ProxyUser.groups`, stamped into the request's `auth_info` by
   `Proxy.CallerGroups` where pipelines run, and the `caller_group`
   condition that reads them. "Where it may sign in" moved to step 2: until
   the reverse door signs anyone in, the forward door is the only place, and
   a setting with one possible value would do nothing. The `proxy_user`
   condition stays as it is until the name is decided.
2. Built: `Accounts.ProxyUserApiKey` (hashed, shown once), `ProxyUser.all_reverse_sites` and `reverse_site_ids`, proxy users
   with no forward methods, and `ReverseSite.sign_in` (`open`, `optional`,
   `required`) with `api_key_header`, decided per request by
   `Proxy.ApiKeySignIn` at both reverse codecs. The key's header is removed
   before pipelines, recording and the upstream see it, which is the
   reverse door's part of step 5. A refusal is a 401, recorded as
   `proxy_refused` / `unauthenticated`. A stored policy keeps applying when
   the licence lapses.
3. Built: `Pipeline.access_groups` and `access_proxy_users`, checked by
   `Pipelines.Access` as `Runner.cascade_step/2` enters a picked pipeline.
   A caller the block does not allow, an anonymous one too, stops on a 403
   error of type `forbidden` that no On error sees, and no lower-priority
   pipeline runs. Scopes wait for step 4, which brings tokens that carry
   them. A Call step's pipeline is not checked.
4. Built: `Accounts.TrustedIssuer` (`iss`, key set URL, audiences, the
   subject, scope and groups claims, whether unmapped subjects sign in) and
   `Accounts.ProxyUserJwtSubject` (issuer and subject to proxy user);
   `ReverseSite.sign_in_methods` (`api_key`, `jwt`, `client_certificate`)
   and `trusted_issuer_ids`, decided per request by `Proxy.ReverseSignIn`
   over `ApiKeySignIn`, `JwtSignIn` (asymmetric algorithms only, `exp`
   required, a minute's leeway) and the client certificate store; key sets
   in `Proxy.JwksCache`, fetched through the proxy as the tenant; the
   reverse TLS listener asks for a certificate only at a site that accepts
   one; `Pipeline.access_scopes`, all required. Decided for the open
   question below: an unmapped caller signs in only where its issuer says
   so, and then carries the groups of the issuer's groups claim.
5. Built: the credential that signed in is removed at the door (since
   step 2), except a token at a site with `ReverseSite.pass_token_upstream`;
   the Assert caller step (`Plugins.AssertCaller`) adds an
   `Alternera-Caller` JWT signed with the tenant's key
   (`Accounts.CallerSigningKey`, ES256, made on first use, rotated by the
   tenant admin, a retired key published for a day), published at
   `/.well-known/alternera/<tenant_id>/jwks.json` on the web port
   (`Proxy.CallerAssertion`, `CallerKeysController`); the `caller_scope`
   condition. Decided: one key per tenant, the key set on the web port, a
   step rather than a site setting. A Call step's pipeline still does not
   check its access block: the calling pipeline chose to call it.
6. In part, researched in `docs/API_GATEWAY_AUTH_STEP6_RESEARCH.md`.
   Built: `${caller.*}` in templates and a script's `req.caller`; `act`
   in the caller assertion, naming the proxy user a Request step acts as;
   the tenant's client credentials token endpoint
   (`POST /oauth/<tenant_id>/token`, `Proxy.AccessToken`) with the
   `tenant_token` sign-in method at reverse sites. Waiting for a tenant
   that needs them: an external policy step, token introspection
   (RFC 7662) and token exchange.

## Open questions

- The name. "Client" collides with HTTP client in the code and the guide;
  "consumer" is Kong's word; "caller" reads well in conditions. The resource
  stays `ProxyUser` until this is decided, and a rename is its own change.
- Rate limits and quotas per client: every gateway ties them to the same
  identity. Not in this note.
- Decided in step 4: a JWT caller with no client record is refused unless
  its issuer accepts unmapped subjects, and then its groups come from the
  issuer's groups claim. Revisit when a tenant wants groups mapped per
  issuer rather than read as they are.
