---
title: Fail
section: Pipeline plugins
order: 14
summary: Pipeline plugin that fails on purpose, for a try or On error to handle.
verified: "0.1.0"
---

A **Fail** step fails on purpose, for a [try](pipelines.md#choice-and-try) or
[On error](pipelines.md#on-error) to handle:

```json
{"plugin": "fail", "settings": {"type": "not_found", "message": "no route for ${path}", "status": 404}}
```

**Error type** is a slug of your choosing (`failed` when left out),
**Message** a template, and **Status**, optional, a number of 100 to
599 that On error can answer with (`"status": "${error.status}"` in a
Respond). When nothing answers, the client gets the
[error answer](pipelines.md#the-error-answer) with that status (502 without one),
the type as its `code` and the message as its `message`, at every detail
level: write the message for the client, and never put an internal
reason in it. **Error target**, optional, a template of at most 256
bytes, names what in the request the error is about:

```json
{"plugin": "fail", "settings": {"type": "bad_request", "status": 400, "message": "q is required", "error_target": "q"}}
```

It is the answer's `target` and `${error.target}` in a catch or On
error. Like the message it takes plain variables (`${var.field}`), never
a secret, and when it resolves to nothing there is no target. A Fail step with **On failure: Go on** is recorded as
failed and the steps after it run, like any failed step. A script fails
the same way with [`fail(type, message, status)`](plugin-script.md#failing-on-purpose),
when the decision is easier to make in the script; unanswered, a
script's failure is answered as any step's, 502 and a fixed message at
the default detail level.

Add one to a pipeline from [**Pipelines**](app:/pipelines).
