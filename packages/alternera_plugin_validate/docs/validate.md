---
title: Validate JSON
section: Pipeline plugins
order: 14
summary: Pipeline plugin that checks a JSON body against a JSON Schema.
verified: "0.9.0"
---

A **Validate JSON** step checks the body of its side's message, the request
in Before and the response in After, against a JSON Schema: to refuse a
malformed request before it reaches the upstream, or to catch an
upstream that breaks its contract. The body is left as it is. Add one to
a pipeline from [**Pipelines**](app:/pipelines).

The step was called Validate before; its plugin id is still `validate`,
so stored and exported pipelines are unchanged.

```yaml
- plugin: validate
  configuration:
    schema:
      type: object
      required:
        - texts
```

**JSON Schema** (`schema`) is at most 256 KiB as JSON. Its `$schema` names
the version: 2020-12, 2019-09 (read as 2020-12), or draft 7, 6 or 4; a
schema without `$schema` is read as draft 7, so a schema written for draft
7 that names 2020-12 is read by 2020-12's rules (an array under `items`,
for one, is refused: 2020-12 writes it as `prefixItems`). A `format` the proxy knows
(`email`, `date-time`, `uuid`, `uri` and the like) is checked, and one it
does not know is ignored. A `pattern` is read as JavaScript reads one, so
`\d`, `\w` and `\b` match ASCII characters only: `^\d+$` refuses `"٤٢"`,
and `^\w+$` refuses `"café"`; write `\p{Nd}` or `\p{L}` to accept other
digits or letters. A `$ref` must point inside the schema: the proxy
never fetches one. The step's section gives it its side; the stored step
names none.

## Stored schemas

A [stored schema](pipeline-schemas.md), kept on its API definition's
**Schemas** tab, is referred to by its name, in place of the schema or anywhere inside
one:

```yaml
- plugin: validate
  configuration:
    schema:
      $ref: registry:orders/Order
```

The step reads the stored schema when its pipeline is prepared, together
with every stored schema that one refers to. A save refuses a name the
tenant has no schema of. A schema in draft 4 or 6 cannot refer to a
stored one. With release control on, live traffic reads the version the
active release holds, and traffic in an environment that follows saves and pipeline tests the newest.

A reference can name a release of its namespace instead:
`registry:orders/Order@^1.4` (see
[Versions of a schema](pipeline-schemas.md#versions-of-a-schema)).
**Schema versions**, under the schema in the editor, lists each namespace
the references name with the version they read, suggests its releases,
and writes a version you type into every reference of that namespace.

## Schemas by status

A response often has a different shape per status: an order on `200`, a
problem report on `4XX`. On a response (a step in After), **Schemas**
switches from **One schema** to **By status**, a list of statuses each
with its own schema (`schemas`):

```yaml
- plugin: validate
  configuration:
    schemas:
      "200":
        type: object
        required: [id]
      4XX:
        type: object
        required: [title]
      default: {}
```

A status is exact (`200`), a class (`4XX`, `4xx` alike) or `default`. The
step checks the body against the exact status's schema, else its class's,
else `default`'s. A response whose status none of them covers is not
checked: the step writes **Valid** true and its record says which status
went unchecked. Switching to **By status** puts the one schema under
`default`; switching back keeps `default`'s schema, or the first row's.

When the body does not match, or is not JSON, the step fails with type
`validation`, and its message says where and why
(`$.texts[1]: type must be string`) without quoting the body. The
error's status is 400 for a request body and 502 for a response body
(the upstream's). Without an [On error](pipelines.md#on-error) the
client gets that status; an On error that answers with
`status: ${error.status}` sends it too.

## When the body is not held

A Validate JSON step needs the body. When the proxy does not hold it, a
Validate JSON step in a pipeline whose **Over the limit** is Refuse fails as
any body step does, with `body_too_large` or `body_unavailable`
([When the body cannot be held](pipelines.md#when-the-body-cannot-be-held)).
In one set to Bypass, where the other body steps are skipped, it fails
with `validation` and the reason instead: when **Allow body
transformations** is off for the tenant
([body matching and inspection](tenant-settings.md#request-body-matching-and-inspection)),
when the body is over the tenant's **Body inspection cap** (also when it
has no declared length and crosses the cap as it arrives, on HTTP/1.1
and HTTP/2 alike), when the proxy's bound on held bodies or the disk
would not take it (`held-bytes budget`, `spool failed`), when its coding
is one the proxy cannot decode, for a request that has no body, for a
`206` partial response and for an event stream. A request that has no
body fails saying so, since a schema describes a JSON value and cannot
allow none; where an operation's body is optional, a
[Validate API definition](plugin-validate_api.md) step reads that from
the definition. A response that has no
body by the protocol (to a `HEAD`, a `204`, a `304`) is not checked.
A body the proxy did not hold fails with status 502 on a request too:
that is the proxy's limit, not something wrong with the client's
request. A request without a body keeps 400.
**Allow body transformations** is on for a new tenant; keep it on for a
tenant whose pipelines validate bodies.

A body the proxy holds on disk and has no memory to read for the check
is not a mismatch: the step fails with `memory_limit` (503 with a
`Retry-After` for a request, 502 for a response), or with
`body_too_large` (413 for a request, 502 for a response) when the read
could never fit, whatever **On mismatch** says.

A schema's `pattern` and `patternProperties` are regular expressions run
on the body for every request the step sees. Keep them simple: a pattern
that backtracks heavily on some input costs time on every such request.
Start a pattern with `^` where you can, avoid two open repeats in a row
(`.*\s*`), and give the text a `maxLength`: a pattern that may try many ways
through a long text can take seconds, and a step with such a pattern costs
every request a little more. A text over its `maxLength` is refused without
trying its `pattern`, and only the length is reported. A check
still running when the step's timeout is up fails the step with `timeout`,
whatever **On mismatch** says.

## Acting on the result

**On mismatch** (`on_invalid`) says what a mismatch is. **Fail the step**, the default,
is what is described above. **Continue** makes it a result: the step
does not fail and the walk goes on, so a
[Choice](pipelines.md#choice-and-try) after it can decide. Under **To**,
a list like a [Request](plugin-request.md) step's, two outputs can be
written:

| Output | What it is |
|--------|------------|
| Valid  | `true` when the body matched, else `false` |
| Errors | a list of `{"path": "$.texts[1]", "message": "type must be string"}`, empty when valid; at most 50, each message at most 500 bytes and each path at most 64 names deep (then `…`), and one last entry `… and N more` when there were more |

A body that could not be checked (not JSON, not held) is a mismatch with
one error saying why, its path empty. The errors name where the body
failed and what the schema asked for, never a value from the body.

```yaml
- plugin: validate
  configuration:
    schema:
      type: object
      required:
        - texts
    on_invalid: continue
    targets:
      - output: valid
        to:
          in: vars
          name: order_valid
      - output: errors
        to:
          in: vars
          name: order_errors
```

The steps after it see both. A [Choice](pipelines.md#choice-and-try)
after it waits for the body, so a branch on **Variable** `order_valid`
equals `false` can answer 422 with `{"errors": ${var.order_errors}}`
while valid bodies go on; a Respond after it can answer with both, and a
later pipeline or a response step can branch on them too. Under **Fail
the step** the rows are not written, since the step fails, but their
values go with the error, and [On error](pipelines.md#on-error) runs in
the body phase the error happened in, so it can answer 422 with
`{"errors": ${error.outputs.order_errors}}`.
