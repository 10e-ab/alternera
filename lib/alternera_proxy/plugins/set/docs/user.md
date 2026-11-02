---
title: Set
section: Pipeline plugins
order: 11
summary: Pipeline plugin that sets headers, query parameters, a body, variables or the response status.
verified: "0.1.0"
---

A **Set** step sets values. Each row writes one place: a header, a query
parameter, a body or a field in one, a variable, or the response status.
The value comes from another place or from the row itself, so a step can
copy, hard-code and combine values without a step per value:

```yaml
- plugin: set
  configuration:
    values:
      - to:
          in: request_body
          path: user.id
        from:
          in: request_headers
          name: X-User-Id
        default: anonymous
      - to:
          in: request_headers
          name: X-Env
        value: staging
      - to:
          in: vars
          name: limits
        value:
          per_minute: 60
```

**To** and **From** are [locations](pipelines.md#sources-targets-and-variables) its
section allows. A row's value is **Text**, a template that takes
`${var.name}`, `${steps.id.output}`, `{{NAME}}` and `{{secret.NAME}}`, or
**JSON**, written as it is. A **From** row may have an **If missing**
value, for when there is nothing to read.

Rows run in order, and each sees what the rows before it wrote. A row
with nothing to read and no **If missing** is skipped and named on the
step's record; the other rows go on. A step whose rows were all skipped
is skipped. A write that fails fails the step, and none of its rows take
effect.

A step with a row on its section's own body runs on the body, all its
rows with it, as a Transform does: the proxy holds the body, and the
pipeline's **Over the limit** decides what happens to the whole step when
it cannot. By then the request line and the
status line have been settled, so such a step cannot write a query
parameter or the response status: the editor refuses it on save, and
those rows belong in a step of their own.

A header copied to a variable is treated as that header wherever the
variable is recorded or shown, so it goes to a whole variable, not a
path inside one.

Add one to a pipeline from [**Pipelines**](app:/pipelines).
