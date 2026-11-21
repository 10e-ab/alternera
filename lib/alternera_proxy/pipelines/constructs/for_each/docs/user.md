---
title: For each
section: Pipeline plugins
order: 17
summary: Pipeline plugin that runs a pipeline once for every element of a JSON array.
verified: "0.1.0"
---

A **For each** step runs a pipeline once for every element of a JSON
array, one after the other, and collects what each run returns: to
fetch the details of every order in a list, or to reshape each element
with steps of its own. The pipeline is another one you pick, or steps
the loop holds: choose **Pipeline** or **Inline steps** at the top of
the step. Add one to a pipeline from [**Pipelines**](app:/pipelines).

```yaml
- type: for_each
  configuration:
    pipeline_id: "0192f0c4-…"
    each:
      in: vars
      name: orders
    inputs:
      - name: customer
        value: ${path.id}
    on_item_error: collect
    on_empty: skip
    max_items: 200
    targets:
      - output: body
        to:
          in: vars
          name: parts
```

- **Each** (`each`) picks the array: a variable, a step's output, a JSON
  path in a body, or text that holds a JSON array. Anything else fails
  the step with `invalid_items`.
- **Inputs** (`inputs`) are passed to every run as a
  [Call](plugin-call.md#inputs-and-the-result) passes them, resolved
  once; they cannot be named `item` or `index`.
- **If an element fails** (`on_item_error`): **Stop and fail the step**
  (`stop`, the default) fails the step with that element's error, which
  names the element; **Go on and collect the errors** (`collect`) leaves
  null in that place and adds the failure to the **Errors** output (an
  index, a type and a message).
- **If there are no elements** (`on_empty`), for an empty array or an
  **Each** that reads nothing (blank text and a JSON `null` count as
  nothing), say when a queue poll brought no messages: **Return an empty list** (`run`, the default) runs nothing
  and gives `[]` as the results; **Skip the step** (`skip`) skips it, so
  its To rows write nothing; **Fail the step** (`fail`) fails it with
  `no_items`. In a preview, a step that calls outside, such as a queue
  poll, only says what it would call and gives no output, so an **Each**
  that reads it reads nothing; the step is then skipped rather than
  failed. Saving warns when **Each** reads a variable no step before
  it writes, unless the step fails on no elements, so a mistyped name
  does not pass unnoticed.
- **At most** (`max_items`): 1 to 1000 elements, 100 when left empty; a
  longer array fails with `too_many_items` before anything runs.

The pipeline reads the element as `${input.item}` and its position, from
0, as `${input.index}`, next to the inputs. A pipeline that declares
parameters gets `item` and `index` only if it declares them.

Each run is on its own: fresh variables and step outputs, and what it
changes on the message is dropped. Only its result comes back, so end
the pipeline with a [Return](plugin-return.md) step or a step that
produces something. A run cannot answer the request: a pipeline that
does fails the step with `invalid_result`.

The results, in order, are the step's **Results** output (`body`),
written where its To rows (`targets`) say.

## Inline steps

With **Inline steps** the loop holds its steps under **Each element**,
as a Cache holds its own; in YAML they are the step's `steps`, beside
its `configuration`:

```yaml
- type: for_each
  configuration:
    each:
      in: request_body
      path: items
  steps:
    - plugin: return
      configuration:
        value: ${input.item.sku}
```

They are an anonymous pipeline, saved, versioned and exported with the
one around them, and they behave as a called pipeline does. Nothing
outside reaches them but inputs: they read `${input.item}`,
`${input.index}`, the rows you add to **Inputs**, and their own
variables and step outputs. To use a variable, add an input row whose
source is that variable and read `${input.<name>}`. Saving refuses a
step inside that reads a variable, a step output or a path value from
outside, an input the loop does not pass, and a Continue or Upstream.
Nothing outside reads what the steps inside leave either, only the
loop's outputs.

**Make it a pipeline** turns the steps into a private pipeline of their
own, saved at once, and points the loop at it. Discarding your draft
afterwards, or taking theirs over it, deletes that pipeline again,
unless something else calls it or you changed it.

## Limits

The runs share the pipeline's deadline, 10 seconds by default, and the
step's timeout. Running out of either stops the loop, whatever **If an
element fails** says. Fifty calls of 300 ms need a longer deadline.

The loop runs in one phase: the step's side, or that side's body phase
when **Each** or an input reads the body. Only the pipeline's steps of
that phase run, plus Return, Fail, Respond and those that read no body
and write only variables. So a loop over a variable does not run a
Transform of the body, and a loop over the body does not run a Rewrite
of a header. A Choice in the loop is decided in that phase too, also one
that follows a Call or a step of the body, which outside a loop waits
for the body. Saving the pipeline that holds the loop warns about the
steps that will not run, by name. Saving the called pipeline does not,
so save the loop again after changing what it calls.

A loop over the request body runs once the body has arrived, and a
[Respond](plugin-respond.md) after it, in its section or the
Implementation after Before, waits for it. A Respond ahead of the loop
answers before the body arrives unless it reads the body itself, so the
loop does not run, and saving warns about it.

The execution shows the first 20 runs and every failed one.
