---
title: Async
section: Pipeline plugins
order: 17
summary: Pipeline plugin that starts another pipeline, or steps of its own, without waiting for it.
verified: "0.9.0"
---

An **Async** step starts another pipeline, or steps of its own, and goes
on at once, without waiting for it: to send an audit record, call a
webhook or warm a cache while the request carries on. Nothing the run
does comes back to the request. Add one to a pipeline from
[**Pipelines**](app:/pipelines).

```yaml
- type: async
  configuration:
    pipeline_id: "0192f0c4-…"
    inputs:
      - name: order
        value: ${path.id}
    run_timeout_ms: 10000
    when_full: fail
```

## What the run sees

The started pipeline runs as a [Call](plugin-call.md) runs it: its
Before, its own Implementation steps and its After, without its
Continue or Upstream. It runs in a request of its own, not on this one,
so the **inputs** are all it sees of this request: it reads them as
`${input.<name>}`, resolved when the step runs. A header, a path value,
a variable or the body it needs is passed as an input row. An input may
hold the tenant's plain variables (`{{NAME}}`) but not a secret, which
the run in its own request could not fill in: the save refuses one.

What it returns is not read. The step's one output, **Run**
(`exchange_id`), is the id of the exchange the run is recorded under,
for a later step to log or send on.

## Steps of its own

Instead of `pipeline_id`, the step can hold the steps it runs, under
`steps` beside its configuration, as a [For each](plugin-for_each.md)
can:

```yaml
- type: async
  id: audit
  configuration:
    inputs:
      - name: order
        value: ${path.id}
  steps:
    - plugin: request
      configuration:
        url: https://audit.example.com/orders/${input.order}
```

They run as a started pipeline's would, in the run's own request,
wherever the step stands, so they see only the inputs and what they
write themselves: a variable or a path value of this pipeline is passed
as an input row. They hold no Continue or Upstream. The run is recorded
under this pipeline.

**Make it a pipeline** turns the steps into a private pipeline of their
own, saved at once, and points the step at it, as on a
[For each](plugin-for_each.md). Discarding your draft
afterwards, or taking theirs over it, deletes that pipeline again,
unless something else calls it or you changed it.

## In the editor

The step's form picks what it starts with **Pipeline** or **Inline
steps**. Switching to **Pipeline** keeps the steps in your draft, so
switching back brings them again; saving with **Pipeline** chosen drops
them. **Inline steps** draws the steps in a lane of their own under the
step, in the list, the flow and Text, where you add, move and edit them
as anywhere else. **Inputs** are the rows the run reads, and below them:

- **Run as**: the proxy user the run is made as, empty for the one this
  exchange signed in as.
- **Run timeout (ms)**: `run_timeout_ms`.
- **If no run slot is free**: **Fail the step** or **Skip the step**
  (`when_full`).
- **At most at once**: `max_parallel`, 1 to 1000, empty for the tenant's
  limit alone.
- **Record runs, as exchanges under this one**: `record_runs`.

Only what differs from the default is stored.

## Finding the run

In a pipeline's executions, the step's row has a **Run** link to the
exchange the run is recorded under, in [**Search**](app:/search). There
is none when the run was not recorded, or in a test or a preview, which
start no run. A run of the step's own steps is recorded as one execution
of this pipeline, holding those steps, so the flow's **As recorded**
view of the exchange that started it shows what each of them did, read
from the run, once it has finished. That execution is marked **async
run** in the pipeline's executions and on the **Executions** tab with
**Started by** set to
[**Async step**](app:/pipelines?pipelines_tab=executions&pipelines_source=async),
which lists every Async step's runs apart from traffic; it names the
step and links to the exchange that started it.

The [**Metrics**](app:/monitor?monitor_tab=metrics) tab counts, per
pipeline, the runs its Async steps started (**Async runs**), the steps
that found no free slot (**Async full**), and the runs of its own steps
that failed (**Async failed**), so a step at its limit or failing shows
without reading executions. Such a run is counted apart from the
requests the pipeline matched: a failed one never raises its
**Failed**. The pipeline's health on
[**Pipelines**](app:/pipelines) says how many of them failed.

## Who the run is made as

The run is made as the proxy user this request signed in as, unless the
step names another in `proxy_user_id`, one that pipelines may act as. A
request that signed in as no proxy user, such as one on a reverse
site, needs `proxy_user_id`: without it the step fails with
`no_proxy_user`.

## Limits

- **Time.** A run ends at `run_timeout_ms`, 10 seconds when left empty
  and at most 600 seconds. The run's time is not taken from this
  pipeline's deadline. The step's own **Timeout** under **Policy** bounds
  only the step, which starts the run and goes on.
- **How many at once.** A tenant has at most its
  [**Async runs**](tenant-settings.md#async-runs) setting's runs in
  flight on each proxy node, 50 unless changed, and `max_parallel` limits
  one step's runs further. When no
  slot is free the step fails with `async_full` (`when_full: fail`, the
  default), or is skipped and the request goes on (`when_full: skip`).
  A target that hangs keeps its slots until the runs time out, so with
  `fail` every request that reaches the step fails until slots free.
  Catch `async_full` in a [try](pipelines.md#choice-and-try) to do the
  work another way.
- **Failures.** A run that fails is recorded as a failed exchange of its
  own; it never fails this request. The step fails only before the run
  starts: an input that does not resolve (`input_error`), a pipeline
  that is disabled or gone (`not_found`), no proxy user, or no slot. A
  run of its own steps fails the same way: in its own exchange.
- **No guarantee.** A run in flight when the proxy stops is lost, and
  two runs started in order may finish in any order.
- **Tests and the preview.** A pipeline test and the preview start no
  run: the pipeline, or the step's own steps, run at the step instead,
  and the request goes on after them. They see what a run sees: the
  inputs, and a request of their own. What they do to the message is
  dropped, their steps are shown under the step, and a failure is shown
  there without failing the step. A Request step inside is answered
  from the test's stub; a test saved from traffic takes those answers
  from what the run recorded. A call with no answer is shown under the
  step and does not fail the test. Of a started pipeline only the steps that run on
  the request head run: its After and its body steps do not. In a test
  the run has always finished before the next step; live it usually has
  not, so a test should not count on that order.

With `record_runs: false` neither the run nor the calls its steps make
are recorded, and a run that fails is not counted on the
[**Metrics**](app:/monitor?monitor_tab=metrics) tab either (not as
**Async failed**, nor as a failure of the pipeline it ran): it shows only
as a warning in the proxy's log. The step's **Async runs** and **Async
full** counts still include it.
