---
title: Call pipeline
section: Pipeline plugins
order: 16
summary: Pipeline plugin that runs another pipeline of the tenant on the current exchange.
verified: "0.9.0"
---

A **Call pipeline** step runs another pipeline of the tenant on the
current exchange, so a piece of logic lives in one pipeline and every
pipeline that needs it calls it. Add one to a pipeline from
[**Pipelines**](app:/pipelines).

```yaml
- plugin: call
  configuration:
    pipeline_id: "0192f0c4-…"
```

The step holds the called pipeline's id (`pipeline_id`), so renaming
that pipeline does not break the call. In the editor, once a pipeline is
chosen, **Edit** beside it opens that pipeline's editor (unsaved changes
here wait in the draft; in the Workbench, split it beside this one and
this pipeline's preview runs its
[unsaved draft](pipelines.md#previewing-against-the-recorded-exchange)).

## What a call runs

A call runs the called pipeline's Before, its Implementation's own steps
and its After, in that order, on the side the Call step stands on (from
a catch or On error, the side of the error), on the message as it
stands; what the called pipeline writes to the request or the response
is there for the steps after the call. Its variables are its own: each
call starts with none, and the caller's are as they were when it
returns. What it works out comes back as its
[result](#inputs-and-the-result).

A Continue or Upstream in the called pipeline's Implementation is
skipped: a call runs a pipeline's steps, it does not hand the request
on. So a pipeline that matches traffic with a pivot can be called too,
and a [private](pipelines.md#private-pipelines) pipeline is one that
only a call runs. The called pipeline's host pattern, conditions,
priority, On error and deadline do not apply: it runs on the caller's
budget, and a failure in it is the calling step's (its On failure, the
enclosing try, the caller's On error), with the called pipeline's failed
step as `${error.step.…}`. Its step outcomes are listed under the
calling step.

A called step that reads no body and writes only variables runs in the
first phase the Call step runs in on that side of the exchange: the head
from a Call before any body step, the body phase from a Call in a
[choice that waits for the body](pipelines.md#choice-and-try). Such a
pipeline can be called from either place. A called step that needs the
body runs in the body phase, as it would in the caller; one that only
works on the head runs only when the Call runs in the head.

## Inputs and the result

A Call step can pass **inputs** and gets the called pipeline's
**result** back:

```yaml
- plugin: call
  configuration:
    pipeline_id: "0192f0c4-…"
    inputs:
      - name: item_number
        value: ${path.id}
      - name: who
        from:
          in: request_headers
          name: X-User
    targets:
      - output: body
        to:
          in: vars
          name: part
```

Each input has a name and either a `value`, a template, or `from`, a
[source](pipelines.md#sources-targets-and-variables); both are read in
the calling pipeline before the call. A `value` may hold the tenant's
[variables](variables-and-auth-profiles.md) (`{{NAME}}`) and secrets
(`{{secret.NAME}}`); a secret stays a reference that only a call to the
upstream fills in. The called pipeline reads an input as the
source `{"in": "input", "name": "item_number"}`, as `${input.item_number}`
in a template (`${input.item_number.<path>}` inside a JSON value), as an
`input` condition in a choice or catch, and as `input.item_number` in a
script. An input holds at most what a variable may; a larger value, or
a source that cannot be read, fails the Call step with `input_error`.
An input the Call step did not pass reads as missing. A called
pipeline sees only the inputs its own caller passed, never those of the
pipeline that called its caller. That includes [path
parameters](pipelines.md#path-templates): a called pipeline reads none of its
caller's, so the caller passes one on as an input (`"value":
"${path.id}"`).

The **result** is what the called pipeline's
[Return](plugin-return.md) step names or, without one, the output of
its last step that produced one: a Request's body, a Script's or
Transform's result. It is the Call step's `body`
[output](pipelines.md#step-outputs), so later steps read it as
`${steps.<id>.body}`, and its To rows (`targets`) write it where they say; with no rows it is
only kept. A Return ends the called pipeline: none of its later steps
run, those that wait for the body included. Among an Implementation's own steps a row to the response
body makes the result the response:

```yaml
targets:
  - output: body
    to:
      in: response_body
```

An endpoint can therefore be one Call step, and the After of the
pipelines around it runs on that response. A result that is JSON (a
Script's table, a Request's JSON body) written as the whole response
body gives the response `Content-Type: application/json`, unless it
already names a JSON type; a text result leaves the Content-Type as it
is.

Each call starts with no step outputs: the called pipeline does not see
the caller's, nor those of an earlier call to it, and the caller does not
see the called pipeline's. The save of a called pipeline that declares
nothing warns about an input that no Call step calling it passes.

A Script without a To list (no `targets`) writes its side's whole body,
so it waits for that body, and a request with none (a `GET`) never runs
it. A Script meant to give a called pipeline its result takes an empty
To list (`"targets": []`): it then writes nothing, runs on the head, and
what it returns is still the pipeline's result.

### The inputs in the editor

In the editor the Call step lists the inputs the chosen pipeline reads,
one field each, for a template; for a pipeline that
[declares its parameters](#declared-parameters), the parameters it
declares, the required ones first. An input stored with `from` shows its
source instead of a field, where it can be changed; choosing **Text or a
template** as its kind makes it a template field.

A template field suggests what it can read: an empty field lists it
all, and typing `${`, or a word of two letters or more, lists the
references that match it. The match is loose: the letters typed need
only appear in order, so `sreq` finds `${steps.parse-request.request}`,
with the matched letters in bold and the closest matches first. A word
typed outside `${` stays plain text unless you pick a suggestion. Arrow
keys and Enter pick one, written as the whole reference; inside `${`
the closest match is already chosen, so Enter or Tab takes it.

The list holds:

- the request's facts (`${method}`, `${path}`, `${client_ip}`, …);
- this pipeline's declared parameters (`${input.<name>}`);
- the variables its steps write (`${var.<name>}`): those of the whole
  pipeline, including ones a later step writes;
- the parameters of its path template (`${path.<name>}`);
- its declared context names (`${context.<name>}`);
- the outputs of the steps before this one (`${steps.<id>.<output>}`, a
  headers output's known names too).

## Declared parameters

A pipeline can say what it takes, the way a function signature does:
its **parameters** (`parameters`), each with a name, required or
optional, a type, a kind, a default for an optional one and a
description. The kind says who fills it: `input` (the default, **From
the caller** in the editor) is passed by a caller,
`inner` (**From the inner pipelines**) is written by the pipelines
inside a wrapper (see [Inner parameters](pipelines.md#inner-parameters)).
Both kinds are read the same way, as `input.<name>`. This section is about input
parameters. A kind is named for who fills it; `call` and `wrapper`, the
names these kinds had before, are refused when a pipeline is saved or
imported.

```yaml
parameters:
  - name: name
    required: true
    description: the name to greet
  - name: lang
    default: en
    description: sv, de or en
  - name: limit
    type: number
    default: 10
```

The type is `text` (the default), `number`, `boolean` or `json`. A
value is converted to it before the pipeline runs:

| Type | Takes | Fails on |
|------|-------|----------|
| text | any value; one that is not text becomes its JSON text | nothing |
| number | a number, or a text that reads as one (`"20"`) | anything else |
| boolean | `true`, `false` or their text | anything else |
| json | any value; a text is parsed | a text that does not parse |

A Call step's input is text, so write a boolean as `true` or `false`
and a number as `3` or `1.5`, **without quotes**: the field's value is
what you type, so `"true"` with its quotes is not a boolean. A field of
a boolean parameter suggests `true` and `false`. Saving the calling
pipeline refuses a constant (a value with no `${…}` or `{{…}}`) that the
parameter's type cannot convert; a template is converted when the call
runs. Through the API a JSON `true`, `false` or number is taken too and
stored as its text, but only for a parameter of that type (or `json`).

A pipeline declares at most 32 parameters, each name once whatever its
kind. A required one has no default (a default makes it optional), and
a default must convert to its type and hold at most what a variable may
(64 KiB), as a passed input or a converted value does; saving any other
is refused. A pipeline with no parameters declares nothing and takes
any input, as described above.

When a pipeline declares its parameters:

- **Before any of its steps runs**, each call is checked. An omitted
  optional parameter gets its default, each value is converted, and a
  missing required one, a value that does not convert or a name it does
  not declare fails the Call step with `input_error`, naming the
  parameter and the pipeline. A Try around the Call catches it, as any
  failure of the call. The same holds for
  [`pipeline.call`](plugin-script.md#calling-another-pipeline-from-a-script)
  in a script.
- **Only an omitted input is missing.** An empty text is a value and
  replaces the default. To give a default its turn when the value is
  empty, as with `?lang=`, tick **Don't pass when empty** on the Call's
  input (`"omit_empty": true`): an empty value then passes nothing. A
  `from` source that reads nothing is always left out.
- **Its save** refuses a step that reads an input it does not declare,
  so `${input.nmae}` is caught when it is written, and warns about a
  parameter no step reads and about the Call steps of other pipelines
  that omit a required parameter or pass one it does not declare.
- **A caller's save** refuses a Call step that passes a name the
  pipeline does not declare, or one of its inner parameters, and warns
  about one that omits a required parameter. Neither save waits on the
  other: a pipeline can make a parameter required before its callers
  pass it, and the warnings say
  which calls still fail. A script's `pipeline.call` table is checked
  only when it runs. An import is checked neither way: not against the
  pipeline's callers, nor its own Call steps against the pipelines they
  call, since either may land later in the same import. An imported Call
  that passes a name the pipeline does not declare is kept, and fails
  with `input_error` when it runs; the editor marks the input until it
  is cleared.

In the editor, the **Parameters** panel, below Labels, holds the
declaration, one row per parameter with its **Kind** (the default is
hidden while a row is required). **Declare from the steps** adds every
input the steps read as an optional text parameter (of kind **From the
inner pipelines** on a wrapper when only After, On error or a catch
around the Continue reads it), and a line names the inputs the steps
read that are not declared yet. A Call step's input gets its **Don't
pass when empty** box once it has a value. The MCP tools take and return
`parameters` as well, and `get_pipeline` lists each caller's Call steps
and what they pass.

## Errors and limits

- A pipeline that is disabled or no longer exists fails the call with
  `not_found`; saving a call to a pipeline the tenant does not have is
  refused.
- Calls may form a cycle (the editor notes it) and nest at most 8 deep;
  a deeper call fails with `depth_exceeded`.
- An input that cannot be read or is too large, and a call a declaring
  pipeline refuses, fail with `input_error`.
- A pipeline another one calls cannot be deleted ("tax is called by
  checkout: remove those calls first, or disable it"). A script that
  names the pipeline in quotes,
  [`pipeline.call("tax")`](plugin-script.md#calling-another-pipeline-from-a-script),
  counts as a caller too; one that builds the name while it runs does
  not, so the delete is not refused for it. The MCP tool `get_pipeline`
  and the API's `callers` field list a pipeline's callers before a
  delete is tried ([Using MCP](mcp.md#building-a-pipeline-from-a-program)).
- An export carries the called pipeline's name next to its id, and an
  import into another tenant points the call at the pipeline of that
  name.
