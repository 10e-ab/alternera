---
title: For each
section: Pipeline plugins
order: 17
summary: Pipeline plugin that runs a pipeline once for every element of a JSON array.
verified: "0.1.0"
---

**For each** runs a pipeline once for every element of a JSON array, one
after the other, and collects what each run returns. The pipeline is another
one you pick, or steps of its own: choose **Pipeline** or **Inline steps** at
the top of the step.

**Each** picks the array: a variable, a step's output, a JSON path in a
body, or text that holds a JSON array. Anything else fails the step with
`invalid_items`. **At most** caps the elements (100 unless you say, 1000 at
the very most); a longer array fails with `too_many_items` before anything
runs.

The called pipeline reads the element as `${input.item}` and its position,
from 0, as `${input.index}`, next to the inputs you pass, which are resolved
once. A pipeline that declares parameters gets `item` and `index` only if
it declares them.

Each run is on its own: fresh variables and step outputs, and what it
changes on the message is dropped. Only its result comes back, so end the
called pipeline with a [Return](plugin-call.md#inputs-and-the-result) step or a step that
produces something. A run cannot answer the request: a called pipeline that
does fails the step with `invalid_result`.

With **Inline steps** the loop holds its steps under **Each element**, as a
Cache holds its own. They are an anonymous pipeline, saved, versioned and
exported with the one around them, and they behave as a called pipeline does.
Nothing outside reaches them but inputs: they read `${input.item}`,
`${input.index}` and the rows you add to **Inputs**, and their own variables
and step outputs. To use a variable, add an input row whose source is that
variable and read `${input.<name>}`. Saving refuses a step inside that reads
a variable, a step output or a path value from outside, an input the loop
does not pass, and a Continue or Upstream. Nothing outside reads what the
steps inside leave either, only the loop's outputs.

A loop over the request body runs once the body has arrived, and a
[Respond](plugin-respond.md) answers before that unless it reads the body itself. So a
Respond in the same pipeline stops the loop from running, and saving warns about
it. Send the loop's results to the upstream instead, or read a list from the
head of the request.

**Make it a pipeline** turns the steps into a private pipeline of their own,
saved at once, and points the loop at it. Discarding your draft afterwards
deletes that pipeline again, unless something else calls it or you changed it.

The results, in order, are the step's **Results** output. **If an element
fails** chooses what happens next: stop and fail the step with that error,
which names the element, or go on, leaving null in that place and adding
the failure to the **Errors** output (an index, a type and a message).

The runs share the pipeline's deadline, which is 10 seconds by default, and
the step's timeout. Running out of either stops the loop, whichever you
chose above. Fifty calls of 300 ms need a longer deadline.

The loop runs in one phase: the step's side, or that side's body phase when
**Each** or an input reads the body. Only the called pipeline's steps of
that phase run, plus Return, Fail, Respond and those that read no body and
write only variables. So a loop over a variable does not run a Transform of
the body in the called pipeline, and a loop over the body does not run a
Rewrite of a header. Saving the pipeline that holds the loop warns about
the steps that will not run, by name. Saving the called pipeline does not,
so save the loop again after changing what it calls.

The execution shows the first 20 runs and every failed one.

Add one to a pipeline from [**Pipelines**](app:/pipelines).
