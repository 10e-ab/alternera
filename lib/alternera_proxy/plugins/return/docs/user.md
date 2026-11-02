---
title: Return
section: Pipeline plugins
order: 18
summary: Pipeline plugin that ends a called pipeline's steps with a result.
verified: "0.1.0"
---

A **Return** step ends a called pipeline's steps with a result:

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

`from` reads a [source](pipelines.md#sources-targets-and-variables), `value` is a
template; a step has one of the two. The value is the result of the
[Call pipeline](plugin-call.md#inputs-and-the-result) step that ran the pipeline, and
no step after the Return runs: not the rest of its section, nor the
sections after it.

In a pipeline that no other pipeline calls, a Return only ends the steps
of its side: in Before the Continue or Upstream still runs, and among an
Implementation's own steps the response is what the steps before it
wrote (nothing written fails with `no_response`). Its value is not used
there, and saving such a pipeline warns about it; use
[Respond](plugin-respond.md) to answer.

Add one to a pipeline from [**Pipelines**](app:/pipelines).
