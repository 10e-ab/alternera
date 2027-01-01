---
title: Resource lookup
section: Pipeline plugins
order: 15
summary: Pipeline plugin that reads one resource record, such as a VAT code, by its key.
verified: "0.9.0"
---

A **Resource lookup** step reads one record of a
[resource](resources.md), such as a VAT code or a currency, by its lookup
key, and writes the record to a place of the exchange. Add one to a
pipeline from [**Pipelines**](app:/pipelines).

```yaml
- plugin: resource_lookup
  configuration:
    resource: finance.vat_code
    key: ${var.vat_code}
    target:
      in: vars
      name: vat
```

- **Resource** (`resource`): the resource, as `<package>.<resource>`. The
  list offers the resources of this installation that have a lookup key.
  Saving refuses a resource the installation does not have, or one
  without a lookup key.
- **Key** (`key`): the lookup key, a template such as `${var.vat_code}`
  or `${steps.parse.value}`. In YAML it can also be a location, such as
  `{in: vars, name: code}`, whose value is the key; a number is read as
  its text.
- **Default** (`default`), optional: what a miss writes, a template or,
  in YAML, any JSON value. `null` writes nothing, and the step goes on.

The record is the step's `value` output: a map of its attributes, with
decimals and dates as text, so `${var.vat.rate}` reads a VAT code's rate.
`found` says whether there was a record. The outputs go where the To list
(`targets`) says; a single `target` writes `value`. The step needs one
or the other: saving refuses a step that writes nowhere.

A key with no record, or one that resolves to nothing, is a miss. Without
a default the step fails with `resource_not_found`, which a
[try](pipelines.md#choice-and-try) can catch by name. Any other failure,
such as a database that did not answer, fails with `resource_error`,
unless there is a copy from an earlier lookup: that one is answered, even
when its time has passed.
Records are the current tenant's own.

When the licence does not include resources, the step still saves, and
at run time it fails with `resource_error`. A script reads the same
records with `resources.get` (see [Resources](resources.md#in-pipelines)).
