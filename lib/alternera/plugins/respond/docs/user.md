---
title: Respond
section: Pipeline plugins
order: 12
summary: Pipeline plugin that answers the exchange itself, without an upstream.
verified: "0.9.0"
---

A **Respond** step answers the exchange itself: a fixed answer for an
endpoint that has no upstream, a health check, a refusal, or the answer
to an error in a catch or On error. Add one to a pipeline from
[**Pipelines**](app:/pipelines).

```yaml
- plugin: respond
  configuration:
    status: 200
    headers:
      - name: X-Source
        value: ${var.source}
    body: "{\"status\":\"UP\"}"
    content_type: application/json
```

- **Status** (`status`): 100 to 599, 200 when left out, or a template
  that resolves to one (`${error.status}`); a template that resolves to
  anything else fails the step with `invalid_result`.
- **Headers** (`headers`): name and value rows whose values are
  templates. `Content-Length` and `Transfer-Encoding` are the proxy's
  and refused on save, a value that resolves to a line break fails the
  step, and a `Connection` header is replaced by the proxy's own. A name
  field suggests the common response headers and a value field the
  typical values of the header its row names, such as `no-store` for
  `Cache-Control`, then the template references it can read
  ([What a field suggests](pipelines.md#what-a-field-suggests)).
- **Body source**: **Text** is the **Body** (`body`), a template of at
  most 1 MiB. **From** (`body_from`) reads a
  [location](pipelines.md#sources-targets-and-variables) instead, picked
  as in a Store or Transform step (an earlier step's output among them),
  or an error field or the response status: a value that is not text is
  sent as its JSON, a missing one as an empty body. A step takes one of
  the two: `body` and `body_from` together are refused on save ("give
  body or body_from, not both").
- **Content type** (`content_type`): a template too
  (`${error.answer.content_type}`), with the common media types
  suggested. It adds a `Content-Type` header when
  the headers have none, or none when it resolves to empty; a value that
  is not one header value (over 256 bytes, a line break) fails the step
  with `invalid_result`. On a new step it starts as the content type of
  the response the
  [preview](pipelines.md#previewing-against-the-recorded-exchange) runs
  on; change or clear it.

Templates resolve like a
[Rewrite value](pipelines.md#the-rewrite-and-transform-plugins), with
plain variables only, never a secret: `${var.<name>}`, `${error.<name>}`,
`${error.outputs.<name>}`
([what a failed step selected](plugin-request.md#statuses-errors-and-retries)),
`${method}`, `${path}`, [`${path.<name>}`](pipelines.md#path-templates),
`${client_ip}`, `${request_id}`, `${timestamp}`,
[`${key_exchange}` and `${upstream_key_exchange}`](pipelines.md#key-exchange-conditions),
[`${allowed_methods}`](pipelines.md#answering-405-when-the-path-takes-another-method).
A `HEAD` request, a 204 and a 304 get no body. The status is one of 200..599: a 1xx is never a final answer.

## Where it answers

- In Before, or among the Implementation's own steps, the upstream is
  not asked: the answer is served as a [mock](mocks.md#mock-responses)
  would be, after the request body, if any, is read or drained, and the
  After steps of the pipelines outside this one run on it
  ([how pipelines nest](pipelines.md#how-pipelines-nest)). In Before
  this pipeline's Implementation and After are skipped, and no inner
  pipeline runs; among the Implementation's own steps the answer is the
  response the pipeline makes, and its After runs on it first.
- In After it replaces the response that came back; the upstream's
  status and headers are kept on the exchange as its original response,
  and the After steps of the pipelines outside this one run on the
  answer.
- In a catch or On error it answers the error, in whichever phase the
  error happened.

Its section stops at it. The exchange is recorded with the upstream
**Not called** (on the request) or **Replaced** (on the response), and
its execution names the step.

## Editing the body

In the editor the **Body** is a code editor, as a Script's source is:
JSON is coloured and the placeholders, `${…}` and `{{…}}`, stand out.
**Format** pretty-prints the body, with the placeholders set aside while
the JSON is read, so `"dependencies": ${input.health}` stays as it is.
Only the spaces and line breaks change: keys keep their order and
numbers stay as typed. A body that is not JSON is left alone, and a line
under it says so. Typing `${` lists the references the body can read,
as the Status and header fields do; in On error, the error's fields too.
**Find in body** above it marks every match, as in a Script's source
([Find in script](plugin-script.md)).
