---
title: Authorize
section: Pipeline plugins
order: 13
summary: Pipeline plugin that sends the request with the token of an auth profile.
verified: "0.9.0"
---

An **Authorize** step sends the request with the token of the tenant's
[auth profile](variables-and-auth-profiles.md#auth-profiles) for the
host it goes to, in its `Authorization` header. It is meant for your
clients' traffic through the proxy: a client that should not hold the
service's credentials sends its request without them, and a pipeline on
the service's host adds them. Add one to a pipeline from
[**Pipelines**](app:/pipelines).

It stands in Before only and has no settings. A pipeline whose
**Host** is `api.example.com`:

```yaml
before:
  - plugin: authorize
    configuration: {}
implementation:
  - type: continue
```

## Which token it sends

With an enabled profile for `api.example.com`, a client's
`GET https://api.example.com/v2/orders` through the forward proxy goes
upstream with `Authorization: Bearer <token>`. The profile is the one a
[replay](replay.md) to that URL uses, chosen as
[Which profile applies](variables-and-auth-profiles.md#which-profile-applies)
says, from the URL as it stands at the step (after an earlier Rewrite).
On a reverse site it is the site's upstream, not the public hostname the
client called, unless an earlier step sent the request to another host or
port: then it is that host. A step that changes only the scheme keeps the
site's upstream, with the new scheme. The token is fetched once and
reused until it is about to expire. A profile's `{{VARS}}` take the
values of the environment the request runs in, with a token kept per
environment, and resolve from global variables alone for a request in
none. An
`Authorization` header the client sent keeps its case and only its
value is replaced.

A request to the profile's own **Token URL** (the same scheme, host,
port and path; the query aside) goes on as it came, with no token added
and none fetched: it is a token request, most often the proxy's own
fetch, which goes out through the proxy and so meets the pipeline when
the token endpoint is on the service's host. Its execution says
`token_request: true`.

The header the step writes is added to the exchange's redacted headers,
as a [Configuration](pipelines.md#the-configuration-plugin) step's
**Redact headers** would, so the exchange records `[REDACTED]` in place
of the token whether or not the tenant's own redaction is on. The step's
execution names the profile it used. The editor's preview fetches no
token: there the header reads `(token of auth profile "<name>")`, so you
see which profile applies without a token on the screen.

## When no token can be sent

When no enabled profile applies to the request, or its token cannot be
fetched, the step fails with `auth_failed`, naming the profile or the
URL, never the credentials, and the request is not sent without its
token: the step's **On failure**, a try or
[On error](pipelines.md#on-error) decides what the client gets.
`${error.status}` is empty for it.

## When the service answers 401

The service may revoke a token before it expires. When it answers a
request that carries the step's token with a `401`, the proxy holds that
answer back, fetches a new token and sends the request once more with
it; the client gets the answer to the second request and never sees the
`401`. This happens once per request: a `401` to the new token goes to
the client. Requests that get a `401` at the same time share one new
token. When the new token cannot be fetched, the client gets the
service's `401` as it came, with the pipeline's After steps run on it as
on any answer. A token fetched less than 5 seconds before is not
replaced: a `401` to a token the provider has just issued is the
service's answer to the request, so it goes to the client, and a client
that can make the service answer `401` cannot make the proxy ask the
token endpoint again for every request.

A request can only go again when the proxy still has all of it:

- a request without a body (a `GET`, a `DELETE`, a WebSocket handshake);
- an HTTP/2 request with a body, to an HTTP/2 service, up to 1 MiB, when
  no step holds the body;
- an HTTP/1.1 request with a body, to an HTTP/2 service, up to 1 MiB;
- an HTTP/1.1 request to an HTTP/1.1 service whose body the proxy held
  whole anyway: a call a [Request](plugin-request.md) step makes, or a
  request whose body a step reads.

An HTTP/1.1 request whose body went on to an HTTP/1.1 service as it
arrived, an HTTP/2 request with a body to an HTTP/1.1 service, an HTTP/2
request whose body a step holds, a request that ended with trailers, and
a CONNECT tunnel the proxy does not intercept cannot go again; their
`401` goes to the client. So does a `401` whose body is larger than
64 KiB; from an HTTP/1.1 service the client gets a `502` instead, since
part of the `401` has been read by then.

The exchange is recorded once, with the answer the client got; its
**Timing** section says **Auth token: renewed after a 401, request sent
again**, **Auth token: rejected with a 401 and not renewed** (the
renewal failed: no new token, or a `401` too large to hold), or **Auth
token: rejected with a 401; the request could not be sent again, so not
renewed** (one of the requests above that cannot go again), and the new
token's fetch is an exchange of its own in the same trace. A step
that writes `Authorization` after the Authorize step takes the header
over: its `401` is the client's.

A pipeline's [Request](plugin-request.md) step whose call reaches a
service through a pipeline with an Authorize step gets the same: the
call is sent again with the new token before the step sees the answer.
