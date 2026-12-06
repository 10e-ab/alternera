---
title: Return
section: Pipeline plugins
order: 18
summary: Pipeline plugin that ends a called pipeline's steps with a result.
verified: "0.9.0"
---

A **Return** step ends a called pipeline's steps with a result: the
value the [Call pipeline](plugin-call.md#inputs-and-the-result) step
that ran the pipeline receives. No step after the Return runs, neither
the rest of its section nor the sections after it. Add one to a
pipeline from [**Pipelines**](app:/pipelines).

```yaml
- plugin: return
  configuration:
    from:
      in: steps
      id: canonical
      output: body
- plugin: return
  configuration:
    value: part ${input.item_number}
```

**Result** picks one of the two settings:

- **From** (`from`) reads a
  [source](pipelines.md#sources-targets-and-variables).
- **Value** (`value`) is a template of at most 8,000 bytes, resolved
  with plain variables only, never a secret.

A source with nothing to read gives a null result; one that cannot be
read fails the step with `unavailable`.

In a pipeline that no other pipeline calls, a Return only ends the steps
of its side: in Before the Continue or Upstream still runs, and among an
Implementation's own steps the response is what the steps before it
wrote (nothing written fails with `no_response`). Its value is not used
there, and saving such a pipeline warns about it; use
[Respond](plugin-respond.md) to answer.
