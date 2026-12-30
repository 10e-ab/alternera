---
title: Request
section: Pipeline plugins
order: 11
summary: Pipeline plugin that calls an HTTP or HTTPS service and writes its response into the exchange.
verified: "0.9.0"
---

A **Request** step calls an HTTP or HTTPS service and writes its
response into the exchange: to look something up for the request, to
send a copy of it elsewhere, or to answer with another service's
response. Add one to a pipeline from [**Pipelines**](app:/pipelines).

```yaml
- plugin: request
  configuration:
    method: POST
    url: https://api.example.com/v2/translate?lang=${var.lang}
    headers:
      - name: Accept
        value: application/json
    source:
      in: request_body
    targets:
      - output: body
        to:
          in: vars
          name: translation
      - output: status
        to:
          in: vars
          name: translation_status
      - output: headers
        key: content-language
        to:
          in: vars
          name: translation_language
    as_client_id: "0192f0c4-…"
```

## What the step sends

- **Method** (`method`: `GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `HEAD` or
  `OPTIONS`; `GET` when left out) and **URL** (`url`, required): the URL's
  path and query may hold
  templates (`${var.lang}`, `${path}`, `${path.id}`) and
  [tenant variables](pipelines.md#tenant-variables-and-secrets)
  (`{{VERSION}}`, `{{secret.API_KEY}}`). The scheme, host and port take
  no template and no secret, only a plain variable
  (`https://{{API_HOST}}/v2`), so each
  [environment](variables-and-auth-profiles.md#environments) can call its
  own service. A value that is not a host, or a host and port, fails the
  step with `invalid_request` and nothing is called.
- **Headers** (`headers`): name and value rows; a value takes the same
  templates and variables. A name field suggests the common request
  headers and a value field the typical values of the header its row
  names, such as `Bearer ` for `Authorization`, then the template
  references it can read, as the URL field does
  ([What a field suggests](pipelines.md#what-a-field-suggests)).
- **Send a body** with **From** (`source`): the body sent, chosen like a
  Transform step's [From](pipelines.md#from-and-to). A value that is not
  text, a JSON object in a variable say, is sent as JSON. Without it the
  call has no body.
- **Client** (`as_client_id`): who the call is made as; see
  [the call goes through the forward side](#the-call-goes-through-the-forward-side).
- **Success statuses**, **Follow redirects**, **Retry** and **Send
  traceparent**: see [statuses, errors and retries](#statuses-errors-and-retries).
- **Authorize with the auth profile for this URL**: see
  [authorizing the call](#authorizing-the-call-with-an-auth-profile).

A template's value in the path or query is percent-encoded, all but
`/`: a `#`, `?`, `&`, `=` or space in a variable is sent as data and
cannot end the path or add a query parameter. A
[path template](pipelines.md#path-templates) value (`${path.id}`) has
its `/` encoded too. A value with a `.` or `..` segment (`../admin`)
fails the step with `invalid_request`, so it cannot reach another path
of the service; a path value is split on its `/` for this as well,
since a service that decodes before it resolves reads `..%2Fadmin` as
`../admin`.

A From that is a whole body the pipeline holds on disk (over the
[spool threshold](pipelines.md#body-size)) is sent from there, so a
large body costs the step no memory; a From with a JSON path reads the
body whole, within the exchange's [body limit](pipelines.md#body-size),
and fails the step with `invalid_source` on a larger one. When the proxy
has no memory to spare for the read the step fails with `memory_limit`
(503 with a `Retry-After` for a request, 502 for a response), and with
`body_too_large` when the read could never fit.

## Where the response goes

**To** (`targets`) is a list: each row takes one thing the call returned
and says where it goes. **Add target** adds a row; its first select
offers what a Request step returns:

| Output        | What it is | Where it may go |
|---------------|------------|-----------------|
| Response body | the body as it came to a whole body, with the call's `Content-Type`; as JSON (when it is JSON) to a JSON path or a variable | anywhere a Transform To may write, a path inside a variable too; one row at most |
| Status        | the status of the final response, after redirects and retries | a variable or a path inside one, or the response status |
| Headers       | with a **key**, one header by name (any case); without one, all of them as an object of lower-case names | one header: a whole variable or a header of the step's side; all of them: a whole variable |

A whole-body row takes the call's `Content-Type` with it: the request
or the response it writes gets the service's type, in place of the one
it had, since the type describes the bytes it now carries. A service
that sends no `Content-Type` leaves the message's own, and so does a
Headers row of the same step that writes that `Content-Type` itself:
the row's value is the one written. A JSON path or a variable takes no
type. To give the body another type, set it with a
[Set](plugin-set.md) step after this one.

A header sent twice reads as its values joined with `, `, and a header
the response lacks writes nothing, so the variable stays unset. No two
rows may write the same variable or header, except into different
[paths](pipelines.md#sources-targets-and-variables) of one variable.
The key field suggests the header names the call returned once the step
has run in the preview. A step stored with a single `target` reads as
one **Response body** row, and the editor saves it as a list.

The step's section bounds every row, as for Transform. A step whose
From or To is its side's body runs in the body phase, so it runs only
while the tenant has
[body transformations](pipelines.md#body-transformations) on and the
body is within the cap; otherwise it is skipped, as a Transform step
is. A step that runs in the response body phase cannot write the
response status any more: save refuses a Status row to the response
status there; write the status to a variable instead.

A variable a Headers row writes is treated as that header wherever it
is recorded or shown: the tenant's header
[redaction](recording.md#redaction) and [masking](recording.md#masking)
apply to its value, key by key for all the headers, as well as the
rules for the variable's own name. A step that only reads the status or
the headers still runs the call; without a Response body row the body
is read and dropped.

The response may be up to 16 MiB (a larger one fails the step with
`response_too_large`, and **Retry** does not send it again). A whole-body To takes up to the pipeline's
[body limit](pipelines.md#body-size) instead when that is larger, with
the instance's ceiling for 0; a JSON path or a variable To stays at 16 MiB, since its
response is read into memory. A response over the tenant's
[spool threshold](pipelines.md#body-size) is written to disk as it
arrives, like a held body. A whole-body To takes it from there, so the
exchange carries the call's body without the proxy reading it into
memory; a JSON path or a variable To reads it whole, and the file is
removed. If the response cannot be written to disk, the step fails with
`unavailable`.

## The call goes through the forward side

The call is made as a **client** of the tenant, and goes through the
forward side as that user's own traffic would: the forward-side
pipelines matched on the service's host and that user run on it, mocks
and spies apply, the tenant's outbound protocols and the SSRF guard
apply, and the call is recorded as an exchange of its own, with
**Auth method** `pipeline`. So the step needs no credential value for
the service: either a forward-side pipeline matched on the service's
host and the client adds it, with a Rewrite step that sets the header
the service reads from a secret variable (`Bearer {{secret.API_KEY}}`),
or the step's own header names the secret. Either way the call's own
exchange records the reference, not the value. The call does not leave
the proxy to reach the forward side, so it takes no client connection of
the tenant.

The client must be one a tenant admin has granted to pipelines with
**Pipelines may act as this client** ([clients](members-and-clients.md));
saving a step that names another one, or a user of another tenant or an
inactive one, is refused. A grant removed later fails the step with
`not_found`.

The forward side sees the call as that client: its conditions,
access settings and `${client.…}` variables read the client, not the
caller of the exchange that made the call. The call still carries that
client, so an [Pass client identity](plugin-pass_client_identity.md) step on the
forward side tells the service who the call is for, with the client
as the one acting for it.

Under [release control](pipelines.md#releases), the call runs in the
environment of the exchange that made it, whatever client it acts
as: it reaches the same saved pipelines or release.

A call's exchange links to the exchange whose pipeline made it, and back:
in the [HTTP](app:/monitor?monitor_tab=http) tab the call shows **Called
by**, and the exchange that made calls shows **N calls**
([recording](recording.md)). The step's execution lists each call with
its exchange, method, URL, status, time and attempt, also when the step
failed. In the
[Executions](app:/pipelines?pipelines_tab=executions) tab and the
Pipeline Executions view of an exchange, **Response** under a call opens
what it answered: its status, Content-Type and body, read from the
call's exchange when you open it, and masked as that exchange's details
mask it. A call whose exchange is no longer stored says so.

## Authorizing the call with an auth profile

**Authorize with the auth profile for this URL** (`authorize: true`,
absent when off) sends the call with the token of the tenant's
[auth profile](variables-and-auth-profiles.md#auth-profiles) for the
call's URL, in its `Authorization` header: the profile a
[replay](replay.md) to that URL uses, chosen as
[Which profile applies](variables-and-auth-profiles.md#which-profile-applies)
says (`https`, or `http` when the profile allows it, on the profile's
port; the exact host before the longest `*.suffix`). The token is fetched
once and reused until it is about to expire; a profile's `{{VARS}}`
take the values of the environment the exchange runs in, and resolve
from global variables alone for an exchange in none. A header the step names `Authorization`
keeps its case and only its value is replaced.

The service may revoke a token before it expires, so a `401` gets one
more call with a new token, with the step's retry policy of its own; a
`401` to that call is the step's `http_status` failure, as any status
outside **Success statuses** is. Calls that get a `401` at the same time
share one new token. When
no enabled profile applies to the URL, or its token cannot be fetched,
nothing is sent and the step fails with `auth_failed`, naming the
profile or the URL, never the credentials.

The proxy fetches a profile's token through itself, so with the token
endpoint on the service's host its token request meets that host's
pipelines. A call with **Authorize** made on that token request, for the
same profile, would need the very token being fetched: the step fails
at once with `auth_failed`, saying the exchange is the profile's own
token request, rather than wait until its timeout. The step's **On
failure** decides what the token request gets; by default it fails, and
so does the request that needed the token. Give such a pipeline a
condition that leaves the **Token URL** out, or run the call without
**Authorize**.

Only the call that goes out holds the token. The call's own exchange is
recorded with its credentials redacted, whatever the tenant's redaction
says: the `Authorization` and `Proxy-Authorization` headers read
`[REDACTED]` and credential fields in its bodies (`access_token`,
`client_secret`, `password` and the like) are redacted. The step's
saved output, its execution and its error show the call as the step
built it, without the header.

To add a profile's token to your clients' own traffic rather than to a
call a pipeline makes, use the
[Authorize plugin](plugin-authorize.md) instead; it renews the token on a
`401` too ([When the service answers 401](plugin-authorize.md#when-the-service-answers-401)).
When a call the step makes with **Authorize** reaches a pipeline with an
Authorize step for the same service, the proxy renews there, and the
step does not renew a second time.

## Statuses, errors and retries

A status in **Success statuses** (`success_statuses`, default `2xx`;
entries are `2xx`, `201` or `200-204`) writes To. Any other status fails
the step with `http_status`, the status in `${error.status}`.

The step then writes none of its To rows, but what its Status and
Headers rows selected from that response goes with the error, under the
variable the row would have written: `${error.outputs.order_etag}` in a
template, an **Error** condition on **outputs** with that name in a
branch or catch. A row that writes no variable is named after its output
(`status`, `headers.etag`). The call and the response, its headers and
body included, go with the error as `${error.request.…}` and
`${error.response.…}`
([the error's details](pipelines.md#the-errors-details)), so an On error
elsewhere can answer with what the service said.

A failed call keeps its type. Each reaches the step's On failure, a
catch and On error like any step's error, with `${error.status}` the
status the proxy would have answered:

| Type | When | `${error.status}` |
|---|---|---|
| `blocked` | an address or protocol the tenant does not allow | `403` |
| `connection` | | `502` |
| `response_too_large` | the response was larger than the step reads | `502` |
| `tls` | | `502` |
| `timeout` | | `504` |
| `unavailable` | | `503` |
| `forward_pipeline_failed` | a forward-side pipeline failed the call | `502` |
| `not_found` | the grant is gone | none |
| `depth_exceeded` | | none |
| `invalid_request` | a header value resolved to text with a line break, or a URL value with a `.` or `..` segment, so a value read from the exchange can neither add header lines to the call nor move it to another path | none |
| `auth_failed` | with **Authorize**, no profile or no token | none |

For a type with no status `${error.status}` is empty, so an On error
that answers it names its own.

A redirect is a status like any other, unless **Follow redirects**
(`follow_redirects`) is on:
then at most five redirects to the same scheme, host and port are
followed, each a call of its own. A `303`, and a `301` or `302` after a
`POST`, is followed with a `GET` without a body.

**Retry** (`retry`, an object) re-sends the call: at most **Max attempts**
(`max_attempts`, 1 to 5; 1 when left out, so nothing is retried), with
**Delay (ms)** (`delay_ms`, 0 to 10,000, default 0) between attempts,
growing by **Backoff** (`backoff`: `none`, the default, `linear` or
`exponential`), on the outcomes **Retry on** lists (`on`: `5xx`, `4xx`,
`connection`, `timeout`, `unavailable`, `tls`; in YAML `5xx`,
`connection` and `timeout` when left out). **Other statuses** adds chosen
ones to the same list: `409`, or a range, `500-504`. Every
attempt and every delay counts against the step's **Timeout**; the
forward side does not retry the call again. Without an **Attempt timeout
(ms)** (`attempt_timeout_ms` inside `retry`, 1 to 600,000) an attempt may take all of the
step's time that is left, so a service that holds the first call leaves
none for a retry. With one, an attempt (its redirects included) that has
no complete response after that long fails as `timeout` ("no complete
response within the attempt's … ms"), and the next attempt goes ahead
when **Retry on** lists `timeout`; the step's **Timeout** still ends them
all. Time an attempt waits for its turn at a guard around the step
counts against its own time too. Give it room for the attempts you
want: three attempts of 4,000 ms with their delays fit in a 15,000 ms
step. A retry sends the call again as it was, body and method included,
whatever the method: retry a `POST` only when the service tolerates
receiving it twice (a `timeout` may mean the first one arrived). Every
attempt, and every redirect it follows, is recorded as a call of its own
with its own request, status and time, and the step's execution lists them
in order with the attempt each belongs to. So the exchange shows how many
times a call was tried and what each try got. When a
`429` or `503` asks for a pause with `Retry-After` (seconds or a date),
the next attempt waits at least that long; when the pause runs past the
step's **Timeout**, the step stops retrying and fails with that answer.

A service may use one status for every refusal and say in the body which
one is worth another try. **Retry a status only when the answer's body
says so** (`when` inside `retry`) reads a value in the JSON body of the
answer: **JSON path** (`path`, such as `$.error.code` or
`$.errors.0.message`), **Comparison** (`operator`: `equals`, the default,
`contains` or `regex`) and **Any of** (`values`, one a line), of which one
must match (at most 20). The value is compared as text, and case counts;
spaces around a value in the list don't. With **Max
attempts** above 1, a line under the fields says what is tried again.

```yaml
retry:
  max_attempts: 2
  delay_ms: 500
  on: [409, connection]
  when:
    path: $.error.code
    values: [LOCKED, ALREADY_EXISTS]
```

This step calls once more when the answer is a `409` whose `error.code` is
`LOCKED` or `ALREADY_EXISTS`, and when the connection fails; a `409` with
another code, and any other status, fails the step at once. When you don't
know which status the service uses, list `4xx` and `5xx` and let the code
decide.

- The condition holds for every status in the list, `5xx` and `4xx`
  included. `connection`, `timeout`, `unavailable` and `tls` have no answer
  to read and are retried whatever it says.
- A place in a list is a number after a dot, counted from 0:
  `$.errors.0.message`.
- An answer whose body has nothing at the path, or an object or a list
  there, is not retried.
- An answer whose body can't be read for it is not retried either, and the
  log says why: it is not JSON, is coded in something other than gzip or
  deflate, or is larger as sent than the tenant's body inspection limit
  (1 MiB at most) or than 1 MiB decoded. A `regex` is tried on values of at
  most 4 KB.
- The condition only reads the body: what the step writes, and what
  `error.response` holds when it fails, is the same as without one.

Inside a [throttle or circuit breaker](pipelines.md#throttle-and-circuit-breaker)
every attempt and every redirect first waits for its turn, or is refused
`throttled` or `circuit_open` without being sent; the call's record shows
how long it waited.

**Send traceparent** (`trace_context`) decides whether the call carries
the exchange's trace ([traces](recording.md#traces)) as a W3C
`traceparent` header: **As the tenant's setting** (`tenant`, the
default) follows an earlier Configuration step's
`pipeline_calls_send_traceparent`, else **Send a traceparent on pipeline
calls** in the tenant's settings; **Always** (`send`) sends it;
**Never** (`off`) does not. The call is in the exchange's trace either way; this decides
only whether the service hears of it. When the header is sent, the proxy
writes `traceparent`, and `tracestate` when the client sent one; a value
the step's own headers give them is replaced. With **Never** a
`traceparent` header the step writes goes as written. Left to a
Configuration step, the choice names what applies: an earlier
Configuration step's **Pipeline call traceparent** reads as **always** or
**never**, and the hover names that step, unless a Configuration step
sets this step's Send traceparent itself, which wins.

## As the response

A Request step with no To row makes its call and writes nothing, in
every section: its body, status and headers are kept as its
[outputs](pipelines.md#step-outputs) for the steps after it. A check
whose answer
only a later step reads (a health check, say) therefore needs no row.
Among the Implementation's [own steps](pipelines.md#an-implementation-of-its-own),
To rows make the call's response the response the pipeline makes:

```yaml
targets:
  - output: body
    to:
      in: response_body
  - output: status
    to:
      in: response_status
```

The body row brings the service's `Content-Type` along, so a
[Validate API definition](plugin-validate_api.md) check in After
takes the answer as the service typed it. Copy any other header with a
Headers row, and only the ones you mean to: `Server`, `Alt-Svc` and the
like belong to the service, not to your API.

A status outside **Success statuses** is still an `http_status` error,
so the pipeline's [On error](pipelines.md#on-error) and those of the
pipelines outside it see a failed call, not a response; to pass every status through as the
response (a health check, say), set **Success statuses** to `100-599`.

A service may compress its answer although the step asks for none. A
`gzip` or `deflate` body is decoded before anything reads it, and its
`Content-Encoding` dropped; any other coding fails the step with
`unsupported_encoding`, as does a body that does not decode, or one that
decodes to more than the step can hold: the most its response may be
(above), and 16 MiB for a small answer where the step runs before the body
is read.

## When the step runs

The step waits on the network, so the proxy stops it when its timeout
runs out instead of waiting for it. The call itself ends a little
earlier, a tenth of the step's time and at most half a second, and the
pipelines on the forward side get less time still: a step there that
runs too long fails with `deadline` in that pipeline, which is recorded
with the call's exchange, and the Request step fails with
`forward_pipeline_failed`, its execution naming that exchange. A call
still waiting on its own upstream when the time is up is abandoned. While
the step waits, an HTTP/2 client's other streams on the same connection
wait too.

On the request side, when the tenant matches pipelines on request bodies
([body conditions](pipelines.md#body-conditions)), the proxy first runs
the request's pipelines on its head to decide whether to read the body. A
Request step sends nothing in that first pass: the body is read, and
the step runs once, in the pass that decides. A Request step in Before
therefore always costs reading the body on such a tenant.

A call carries its depth to the forward side: a Request step whose call
comes back to the proxy (a reverse site of the proxy, say) runs that
exchange's pipelines one level deeper, and calls nest at most 8 deep, as
pipeline calls do; the exchange that would go deeper fails with
`depth_exceeded` before any of its steps.

The [preview](pipelines.md#previewing-against-the-recorded-exchange)
sends no call on its own: it shows the step as **would call** the method
and URL **as** the client. To preview the steps after it,
[run the step](pipelines.md#running-a-step-that-reaches-outside): its
call is sent once and its output kept for later previews.
