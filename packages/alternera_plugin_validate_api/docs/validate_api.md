---
title: Validate API definition
section: Pipeline plugins
order: 15
summary: Pipeline plugin that checks a request or a response against an API definition.
verified: "0.9.0"
---

A **Validate API definition** step checks its side's message against one
of the tenant's [API definitions](api-definitions.md). In Before it checks
the request: that the definition has an operation for its method and path,
then that operation's parameters and body. In After it checks the response
to that operation: its status, its declared headers and its body. Nothing
is changed. Add one to a pipeline from [**Pipelines**](app:/pipelines).

## The head first, then the body

The step checks the message's head where it stands among the steps,
and its body once the body is in. In Before it finds the operation and
checks the path, query, header and cookie parameters before the steps after it
that read only the head (a Request that looks something up, a Set);
then, once the request body has arrived, it checks the body against
that same operation. In After it checks the status and the declared
headers on the response head, and the body when it comes.

So a request with a path the definition lacks, or a missing required
header, gets the step's 404 or 400 before a later lookup runs. A request
whose head matches but whose body does not still reaches the head steps
after the check first: the body is not there yet. A step with the
**Body** box off checks the head only.

With **On mismatch** **Continue**, a head mismatch does not stop the
walk: the step reports the head's errors with the body's, once the body
is checked. The execution lists the step once: failed when either
check failed. A head mismatch the step's **on failure: go on** or a
Try's catch takes is not checked again on the body.

In On error, a Try's catch and a For each over something other than the
body, a step runs at one point only. There, on the head, this step
checks the head, and the execution says the body was not checked;
saving a For each like that warns.

Where a [Validate JSON](plugin-validate.md) step checks a body against
the one schema it holds, this step reads everything from the definition,
so a pipeline does not repeat what the definition already says.

```yaml
- plugin: validate_api
  configuration:
    api_definition: Orders API
```

**API definition** (`api_definition`) names a definition on the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab. A save refuses a name
the tenant has no definition of, and a definition a stored step names
cannot be renamed or deleted; a name that is gone all the same when the
pipeline is prepared fails the step. The step reads
the definition when its pipeline is prepared, not on every request.

The step names the definition and, as a rule, no version: the version
is chosen on the definition, as its **Active** version (**Make active**
on its **Releases** tab). Traffic in an environment that follows saves and pipeline tests check
against the draft, the definition as it is stored, so a version being
built can be tried before it is released; saving the definition makes
the next request read it again. With release control on, a pipeline
release takes each definition's Active version and live traffic checks
against what the active pipeline release took, so making a version
active changes nothing live until the next pipeline release. With
release control off, live traffic checks against the Active version as
soon as it is made active. Under the definition's name the editor says
which version that is, or that the definition has no Active version yet:
a pipeline release refuses a step naming a definition without one.

**Own version (rare)** (`api_definition_version`) overrides that for
one step: a version range such as `^1.4` picks the highest release that
matches (see [Version ranges](api-definitions.md#version-ranges)), and
with release control on live traffic picks among the releases that
existed when the active pipeline release went live. `draft` reads the
definition as it is stored for every kind of traffic, and a pipeline
release refuses it. Leave it empty to follow the Active version.

## Finding the operation

The request's path, without the definition's base path, is matched
against the definition's paths, its escapes decoded (`%61` reads as `a`,
but an escaped `/` stays inside its segment) and a trailing `/` that no
path has dropped. A `{name}` in a path stands for one
segment, or part of one (`/files/{name}.json`). A path with fewer
parameters wins over one with more, so `/orders/latest` wins over
`/orders/{id}`. Among the operations at that path, the method picks one; a
`HEAD` the definition has no operation for is checked as its `GET`.

A request outside the base path, or with a path the definition does not
have, fails with status 404; a path the definition has, with a method it
does not have there, with 405. On a response the same lookup finds the
operation the request reached, from the request as it went to the
upstream; a path outside the base path is looked up as it stands, so a
rewrite that strips the base path still finds it. A response to a
request the definition does not describe is not checked: the step
passes and its execution says why (the request side is where such a
request is refused).

## What it checks

**Check** has a box per part of the message, all on by default:

| On a request | What it checks |
|--------------|----------------|
| Path parameters (`path`) | each path parameter against its schema |
| Query parameters (`query`) | each query parameter: present when required, and against its schema |
| Headers (`headers`) | each header parameter, the same way |
| Cookies (`cookies`) | each cookie parameter, read from the `Cookie` header, the same way |
| Body (`body`) | the body against the request body the operation gives for its `Content-Type` |

| On a response | What it checks |
|---------------|----------------|
| Status (`status`) | that the definition gives a response for the status: exact (`200`), class (`2XX`) or `default` |
| Headers (`headers`) | each header the response declares: present when required, and against its schema |
| Body (`body`) | the body against the content the response gives for its `Content-Type` |

A box turned off is stored as `false`. A parameter is text in the request,
so it is read as its schema's `type` says before the schema checks it: an
`integer`, `number` or `boolean` parses, and an `array` splits as its
`style` does (a query parameter sent more than once, the default; commas;
`|` for `pipeDelimited`; spaces for `spaceDelimited`; a cookie sent more
than once, or commas with explode off). A query or cookie value is
percent-decoded after that split, so an encoded comma (`%2C`) stays
inside its item; in a query a space may be sent as `%20` or `+`, and a
pipe as `%7C`. A cookie value in double quotes (`session="abc"`) is
read without them, and every `Cookie` header the request sent is read.

An object parameter is read into its properties as its `style` writes
it, each typed by its property's schema, and then checked as a whole:

| Style | Sent as |
|-------|---------|
| `deepObject` (a query) | `filter[size]=3&filter[color]=red` |
| `form`, the default for a query or a cookie | `size=3&color=red`: a pair for each property the schema names |
| `form` with `explode: false` | `filter=size,3,color,red` |
| `simple` (a path or a header) | `size,3,color,red`, or `size=3,color=red` with `explode: true` |

A `deepObject` parameter is read as an object whatever its schema's
`type` says, and a nested key (`filter[a][b]`) is read as the property
`a[b]`. An empty value (`point=`) is the empty object. An exploded `form`
object whose schema names no properties is not checked, as its pairs
cannot be told from the rest of the query. A property sent more than once
is a list, which an `array` property takes and any other refuses. A
property the schema does not name takes its `additionalProperties`
schema, if it gives one. A parameter given by
`content` rather than `schema` is decoded as JSON when that media type is
JSON, and not checked when it is another. A parameter whose schema has
no single type (a `oneOf`) is only checked for being there. `Accept`, `Content-Type` and
`Authorization` header parameters are not checked, as OpenAPI says to
ignore them.

A property the schema marks `readOnly` need not be in a request body even
when `required` names it, and one marked `writeOnly` need not be in a
response body: OpenAPI makes such a `required` apply to the other
direction only. Sending one the wrong way is not a mismatch.

A body is checked when its media type is JSON (`application/json` or a
`+json` type) and the definition gives it a schema; a body of another type
the definition lists is accepted as it is. These are mismatches:

- a request body the operation does not take;
- a required request body that is empty;
- a body without a `Content-Type`;
- a type the definition does not list;
- a body the proxy did not hold to check (over the body inspection cap,
  body transformations off), named with the other parts that failed.

A request sent without a body (a plain `GET`) counts as an empty one, so
it passes an operation that takes no body.

The `Content-Type` is the head's part of the body check: a type the
definition does not list for the operation (or for the response's
status) fails as soon as the head arrives, before the head steps after
the step run, even when the body itself is not checked. Such an error,
and a body without a `Content-Type`, names `header content-type` as its
`path`. A type is listed when the definition gives it exactly, its
`type/*` or `*/*`, without parameters and in any case. An empty body
(`Content-Length: 0`) and the answer to a `HEAD` keep their type
unchecked, and so do a request sent without a body and a 1xx, 204 or 304
response.

Some response bodies are not checked:

- An empty response body, and the body of a response to `HEAD`. A
  response with no body at all (a `204`, a `304`, the answer to a
  `HEAD`) still has its status and headers checked.
- A response the definition gives no `content` for, whatever its body:
  definitions often leave it out of responses that have one. The
  execution says the body was not described.

The schemas are the definition's own: a `$ref` to
`#/components/schemas/…` and a `registry:` reference to a
[stored schema](plugin-validate.md#stored-schemas) both resolve, and a
schema without `$schema` is read as JSON Schema 2020-12, OpenAPI 3.1's.

## When it does not match

The step fails with type `validation`. Its message names the operation
and, for each part that failed, where and why (`query page: type must be
integer`), never a value from the message. The error's status is 400 for
a request (404 and 405 as above) and 502 for a response, the upstream's
fault. Without an [On error](pipelines.md#on-error) the client gets that
status; an On error that answers with `status: ${error.status}` sends it
too. A definition the proxy could not read, or a part of the message the
step could not read, fails with 502 on either side: that is the proxy's
fault, not the client's. So does a body the proxy did not hold, when
nothing else in the request failed.

**On mismatch** (`on_invalid`) **Continue** reports a mismatch instead of
failing: the step writes **Valid** and **Errors** where its **To** rows
say, the execution shows them, and the walk goes on. That suits a
definition that is still being made to match the traffic. The outputs are
Validate JSON's:

| Output | What it is |
|--------|------------|
| Valid  | `true` when the message matched, else `false`; under `skip_head` or `skip_body`, the part that was checked |
| Errors | a list of `{"path": "query page", "message": "type must be integer"}`, empty when valid; `path` is `path <name>`, `query <name>`, `cookie <name>`, `header <name>` in lower case (`header content-type` for a media type the definition does not list), `status`, `operation` or `body` followed by where in the body, at most 64 names deep (then `…`); at most 50, and one last entry `… and N more` when there were more |

```yaml
- plugin: validate_api
  configuration:
    api_definition: Orders API
    on_invalid: continue
    targets:
      - output: errors
        to:
          in: vars
          name: api_errors
```

A body the proxy does not hold is a mismatch with one error saying why,
as for Validate JSON ([When the body is not
held](plugin-validate.md#when-the-body-is-not-held)). A body the proxy
holds on disk and has no memory to read for the check is not a mismatch:
the step fails with `memory_limit` (503 with a `Retry-After` for a
request, 502 for a response), or with `body_too_large` (413 for a
request, 502 for a response) when the read could never fit, whatever
**On mismatch** says.

## Turning checks off by environment

A response check is worth having where an API is being built and can be
expensive where it is in use: the proxy holds the whole response body
to check it, instead of streaming it to the client. So a
[Configuration step](pipelines.md#plugin-settings) can turn the checks
off for the requests it matches, with two plugin settings that only a
Configuration step sets, one per side:

| Setting | `skip` turns off | Leaves running |
|---------|------------------|----------------|
| **Response check** (`response_check`) | the steps that check the response, in After | the steps that check the request |
| **Request check** (`request_check`) | the steps that check the request, in Before or in an Implementation | the steps that check the response |

Each takes four values:

| Value | What the steps of that side check |
|-------|-----------------------------------|
| `run` | everything their boxes say (the default) |
| `skip` | nothing: they do not run |
| `skip_head` | the body alone: the operation, parameters, status and headers are not checked |
| `skip_body` | the head alone: the operation, parameters and `Content-Type` on a request, the status, headers and `Content-Type` on a response; the proxy holds no body for them |

`run` is also what happens with no Configuration step.
A skipped step does not run: nothing is checked, and the proxy holds no
body for it. With `skip_head` a request the definition does not have
goes on, its body unchecked, and the execution says why. With
`skip_body` the step checks the head where it stands and writes its
outputs there; a response streams to the client unless another step
holds it. Either way the execution's summary of the step says what it
checked and why it left the rest out: `checked: head`, `left_out: body`,
`left_out_by: request_check: skip_body` (or `checked: body`,
`left_out: head` under `skip_head`), so a head-only check in production
reads apart from a full one, where **Valid** covers the whole message. A skipped request check also lets a request through that
the definition does not have, which the step would otherwise fail, so it
is rarely what production wants; a response check only
reports on what the upstream sent.

For production, put the Configuration step in a pipeline that matches
production's hosts and runs outermost (a low **Priority**, Implementation
**Continue**):

```yaml
- plugin: configuration
  configuration:
    plugins:
      validate_api:
        response_check: skip
```

A pipeline that runs later and sets `run` turns the checks back on for
its requests. A skipped step's execution lists it as skipped, "a
Configuration step set response_check to skip". It is skipped in a
pipeline a [Call](plugin-call.md) reaches too. The body still goes
through the proxy's body phase when another step of that side works on
the body, or follows one (a Respond or Fail placed after it), and is
held when such a step needs it held.

## In the drift report

The [drift report](api-definitions.md) reads the step: a pipeline whose
top-level Validate API definition step checks the body against this
definition, and fails on a mismatch, shows its request body and responses
as checked by the definition rather than as missing. The step counts in
any pipeline the operation runs through, a shared one wrapped around the
endpoint included, when it is the check nearest the client. One that checks
against another definition shows them as differing, naming it.
