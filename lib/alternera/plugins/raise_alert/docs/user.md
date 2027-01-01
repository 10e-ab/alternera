---
title: Raise an alert
section: Pipeline plugins
order: 20
summary: Pipeline plugin that raises an alert about the pipeline and the system it calls, or ends it, where the pipeline knows something Alternera's watching cannot.
verified: "0.9.0"
---

A **Raise an alert** step raises an [alert](alerts.md): an order that
failed three times, a nightly run that made fewer invoices than it
should. Alternera already watches all traffic for failing and slow
calls; a pipeline raises its own alerts where it knows more.

The alert is about the pipeline and the system the request goes to, with
nothing to fill in. When nobody has named the host the request goes to,
the alert is about that host and says so. Add one
to a pipeline from [**Pipelines**](app:/pipelines).

```yaml
- plugin: raise_alert
  configuration:
    title: Orders are not reaching the ERP
    summary: Order ${var.order_id} failed three times.
    closes_when: Closes when an order goes through
    kept: ${var.kept_orders} orders
    lost: Nothing
```

- **Sentence** (`title`): what is happening, a template of at most 300
  bytes. The same sentence from the same pipeline is the same alert:
  while it is open, raising it again adds a line to it instead of a
  second alert.
- **Summary** (`summary`), optional: the detail, a template of at most
  2,000 bytes.
- **Action** (`action`), optional: `raise` (the default), or `end` to
  close the open alert with the same sentence. Put an `end` step where the
  flow succeeds, and the alert closes by itself.
- **Key** (`key`), optional: what makes it the same alert, when the
  sentence changes from run to run.
- **Closes when** (`closes_when`), optional: shown on the alert.
- **Kept** (`kept`) and **Lost** (`lost`), optional: what the pipeline
  holds back to send again and what is gone for good, templates of at
  most 200 bytes ("23 orders", "Nothing"). They show under **In short**
  on the alert's page, only when set. Raising the alert again replaces
  them; an `end` step that sets them updates them as it closes the alert
  ("0 orders").
- **Also about** (`also_about`), optional: more systems the alert is
  about, by key, comma separated.
- **Leave out** (`leave_out`), optional: systems (by key) or hosts the
  alert is not about, comma separated, for a system the request goes to
  that is not the trouble.

The templates take plain variables, never a secret. The people with a
part in any system the alert is about are told, and whoever looks after
the pipeline, as for every alert. The step writes nothing and never fails
the request: when a system in **Also about** does not exist, the step
passes without it and the error log says why. A dry run, a preview and a pipeline
test raise nothing. A request's draft or unsaved changes, sent from the app or
called with a draft token, neither raise nor end an alert, in the pipelines
they call too: the step's run says "nothing raised or ended: a draft ran".
Nor does the step while the database is away in
[Database offline mode](database-offline-mode.md#pipelines), and its run says that.
