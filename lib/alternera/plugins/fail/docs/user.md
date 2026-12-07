---
title: Fail
section: Pipeline plugins
order: 19
summary: Pipeline plugin that fails on purpose, for a try or On error to handle.
verified: "0.9.0"
---

A **Fail** step fails on purpose, for a [try](pipelines.md#choice-and-try)
or [On error](pipelines.md#on-error) to handle, or to refuse a request
with an error answer of your own. It fails wherever the run reaches it,
in either [phase](pipelines.md#head-phase-and-body-phase) of its
section. Add one to a pipeline from [**Pipelines**](app:/pipelines).

```yaml
- plugin: fail
  configuration:
    type: bad_request
    status: 400
    message: q is required
    error_target: q
```

- **Error type** (`type`): a slug of lowercase letters, digits, `-` and
  `_`, starting with a letter or digit, at most 64 characters; `failed`
  when left out. A catch matches it in its error types.
- **Message** (`message`): a template of at most 2,000 bytes; `failed on
  purpose` when left out.
- **Status** (`status`), optional: 100 to 599. On error can answer with
  it (`status: ${error.status}` in a Respond).
- **Error target** (`error_target`), optional: a template of at most 256
  bytes naming what in the request the error is about. It is
  `${error.target}` in a catch or On error; when it resolves to nothing
  there is no target.

The message and the target take plain variables (`${var.field}`,
`${path}`, `{{NAME}}`), never a secret. In the editor both suggest the
references they can read, the error's fields too in a catch or On error
([What a field suggests](pipelines.md#what-a-field-suggests)).

When nothing handles the failure, the client gets the
[error answer](pipelines.md#the-error-answer) with the step's status
(500 without one), the type as its `code`, the message as its `message`
and the target as its `target`, at every detail level. Write the
message for the client, and never put an internal reason in it.

A Fail step with **On failure: Go on** is recorded as failed and the
steps after it run, like any failed step. A script fails the same way
with [`fail(type, message, status)`](plugin-script.md#failing-on-purpose)
when the decision is easier to make there; unhandled, a script's
failure (`script_error`) is answered as any step's, 500 and a fixed
message at the default detail level.
