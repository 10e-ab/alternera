---
title: Pipelines
section: Traffic control
order: 10
summary: Match requests by host and conditions, then run plugin steps before and after the response is made, nest pipelines around each other, answer locally, catch failures or call another pipeline.
verified: "0.9.0"
---

A **pipeline** pairs a host and conditions with **steps** in three
sections plus **On error**: **Before** runs on the request,
**Implementation** says where the response comes from (a **Continue**
or **Upstream** step, or the pipeline's own steps), **After** runs on
the response, and **On error** runs when a step fails or the upstream
cannot be reached ([the sections](#the-sections)). Matched pipelines
nest around each other ([how pipelines nest](#how-pipelines-nest)).
Each step is run by a **plugin** ([the table
below](#pipelines-and-steps)); a **choice** runs one of several
branches and a **try** catches the failures of the steps it holds
([choice and try](#choice-and-try)). This page covers the pipeline
model, the editor and the flow view, the preview, tests, executions and
releases.

For a canned answer matched on the request, a
[mock](mocks.md#mock-responses) is the simpler tool. Pipelines run
before mock and spy matching, which uses the address the client asked
for: a rewritten host, path, query or URL does not change what a mock
or spy sees, while headers a pipeline adds or changes (other than
`Host`) do. After steps run on whatever answered, the upstream or a
mock ([pipelines and a mock's answer](mocks.md#pipelines-and-a-mocks-answer)),
before a spy checks the response, so a spy's response assertions see
what the client receives.

## Walkthrough: add a header for one host

1. Open [**New Pipeline**](app:/pipelines/new/flow) and pick **Parallel**
   in the layout switch, for the cards. Give it a **Name** and the
   **Host** `api.example.com`.
2. A new pipeline's **Implementation** starts empty: pick **Upstream**
   there, since `api.example.com` goes through the forward proxy. In
   **Before**, pick
   **Rewrite** from **Add step...**. In the step, pick **Header
   Manipulation** from **Add rewrite...** and under **Add headers** press
   **Add**, then type `X-Env` as the name and `staging` as the value.
3. **Save**, then check in the
   [list](app:/pipelines?pipelines_tab=pipelines) that the pipeline's
   row names the step **rewrite-1 · Rewrite**; hovering it shows its
   summary.
4. On a tenant with a compiled version active, compile and activate a
   new version; interpreted tenants pick the pipeline up on the next
   request ([compilation status](#compilation-status)).
5. Press **Match tester** and **Check match**: **Request Changes** should
   read `Headers added: X-Env` ([the match tester](#the-match-tester)).
   The tester runs in the tenant's current mode, which is why it comes
   after the compile.
6. Send a real request through the proxy. The exchange's badge in the
   **Pipelines** column of the monitor's
   [HTTP](app:/monitor?monitor_tab=http) tab opens the run, which is also
   listed under [Executions](#executions).

## Pipelines and steps

A pipeline is stored as its match (`host_pattern`,
[`private`](#private-pipelines), `conditions`, `priority`, `enabled`,
`labels` and a `description`), its settings
(**Deadline** `deadline_ms`, the [body limit](#body-size), **Log
failures**, the [body index](#body-index), its [parameters](#inner-parameters) and
[context](#context)), its `before`, `implementation` and `after`
sections and its `on_error`. Each step names its plugin by the plugin
id, holds that plugin's settings, has a step id and may have a
description:

```yaml
before:
  - id: rewrite-1
    description: Tag staging traffic
    plugin: rewrite
    configuration:
      rewrites:
        - type: headers
          add:
            X-Env: staging
implementation:
  - id: continue
    type: continue
after: []
on_error: []
```

The examples in this guide are YAML, as the **Text** layout and an export
write a pipeline. The [JSON:API](api.md) and the [MCP tools](mcp.md) take
the same pipeline as JSON, with a step's `configuration` under the key
`settings`.

The steps of a section run in list order, and each sees the message as
the steps before it left it. A pipeline whose Implementation is only a
Continue and whose other sections are empty matches requests and
changes nothing.

Rewrite, Transform and Configuration are described on this page, and
Continue and Upstream with [the sections](#the-sections); the others
have a page each under **Pipeline plugins** in this guide. A plugin may
also bring notes for the [assistant](assistant.md), served with its
topic of the pipeline guide, and recipes of its own, whole pipelines with
tests that the assistant finds beside the shipped ones and the Assistant
group's [Recipes](assistant.md#recipes) page lists with the plugin's id.

| Plugin        | Plugin id       | What it does                                                    |
|---------------|-----------------|-----------------------------------------------------------------|
| Rewrite       | `rewrite`       | Changes the head of the request before it is forwarded, or of the response before it is returned ([below](#the-rewrite-and-transform-plugins)) |
| Transform     | `transform`     | Changes the body of the request or of the response ([below](#the-rewrite-and-transform-plugins)) |
| Set           | `set`           | [Sets](plugin-set.md) a header, parameter, body, variable or the status |
| Script        | `script`        | Runs a [Lua script](plugin-script.md) on the exchange |
| Configuration | `configuration` | Replaces tenant settings, or adds to them, and sets other plugins' settings, for the requests the pipeline matches ([below](#the-configuration-plugin)) |
| Request       | `request`       | [Calls](plugin-request.md) an HTTP or HTTPS service through the forward side |
| Respond       | `respond`       | [Answers](plugin-respond.md) the request with a status, headers and body of its own |
| Fail          | `fail`          | [Stops](plugin-fail.md) its side with an error of the type and message you give |
| Validate JSON | `validate`      | [Checks](plugin-validate.md) a JSON body against a JSON Schema |
| Validate API definition | `validate_api` | [Checks](plugin-validate_api.md) the request or the response against an API definition from the APIs tab |
| Serve API definition | `serve_api` | [Answers](plugin-serve_api.md) with an API definition's OpenAPI document |
| Serve API docs | `api_docs` | [Answers](plugin-api_docs.md) with a page that shows API definitions as browsable docs |
| Authorize     | `authorize`     | Sends the request with an [auth profile's](plugin-authorize.md) token |
| Pass client identity | `pass_client_identity` | [Tells the upstream](plugin-pass_client_identity.md) who the signed-in client is, in a token the tenant signs |
| Call pipeline | `call`          | [Runs another pipeline](plugin-call.md) on the exchange, with inputs, and gives its result |
| For each      | `for_each`      | [Runs a pipeline](plugin-for_each.md) once for every element of a JSON array |
| Async         | `async`         | [Starts another pipeline or steps of its own](plugin-async.md) in a request of its own and goes on without waiting for it |
| Return        | `return`        | [Ends](plugin-return.md) a called pipeline with the result its Call step gets |
| Rate limit    | `rate_limit`    | [Refuses](plugin-rate_limit.md) a request with `429` when its key is over a rate of requests per period |
| Throttle      | `throttle`      | Throttles the rest of the exchange from its place in Before, until its Close in After ([Throttle](plugin-throttle.md)) |
| Circuit breaker | `circuit_breaker` | Guards the rest of the exchange with a circuit breaker, from its place in Before until its Close in After ([Circuit breaker](plugin-circuit_breaker.md)) |
| Response cache | `response_cache` | [Caches](plugin-response_cache.md) the response of the rest of the exchange from its place in Before; its Close in After keeps it |
| Close         | `close`         | Ends what a Throttle, Circuit breaker or Response cache step opened; added and removed with it ([the step and its Close](plugin-throttle.md#the-step-and-its-close)) |
| Store         | `store`         | Does one [operation](plugin-store.md) on a key of a store |
| Resource lookup | `resource_lookup` | [Reads](plugin-resource_lookup.md) one record of a resource by its lookup key |
| JavaScript    | `javascript`    | Runs a [JavaScript script](plugin-javascript.md) on the body |
| Lua 5.4       | `lua54`         | Runs a [Lua 5.4 script](plugin-lua54.md) on the body |
| WebAssembly module | `wasm_module` | Runs an uploaded [WebAssembly module](plugin-wasm_module.md) on the body |
| Camel         | `camel`         | [Calls](plugin-camel.md) an Apache Camel route on a Camel plugin host |
| Anypoint MQ   | `anypoint_mq`   | [Publishes](plugin-anypoint_mq.md) a message to an Anypoint MQ queue or exchange, or consumes, acknowledges or releases messages |
| Amazon SQS    | `sqs`           | [Sends](plugin-sqs.md) a message to an Amazon SQS queue, or receives, deletes or releases messages |
| Continue      | `continue`      | An Implementation: the next matched pipeline runs, then the upstream; After runs on what comes back |
| Upstream      | `upstream`      | An Implementation that calls the site's upstream now, skipping inner pipelines |

A plugin checks its settings on every save, in the editor, over the
JSON:API, through the MCP tools and on import; a step it refuses is
named by its section and step id ("before step rewrite-2: …") and
the pipeline is not saved. What happens when a step fails on traffic is
the step's [error policy](#when-a-step-fails).

### Step ids

A step's `id`, its step id, tells it apart from the pipeline's other
steps in the editor, the pipelines list, the
[executions](#step-outcomes) and the logs; it is not the plugin id in
`plugin`. It is optional when you save, in the editor, over the
JSON:API, through the MCP tools and on import. A step id is letters,
digits, `-` and `_`, starting with a letter or digit (`strip-password`,
`storeRates`), at most 64 characters. It has no `.` or space, because
it stands in templates such as `${steps.<id>.body}`, where a `.` starts
the path. It is used by one node of the pipeline only, whatever the
case (`Fetch` and `fetch` are the same id), across the sections, On error, choices and tries; a
repeat is refused ("on_error step on_error/0: id "tag" is already used
by before step before/0") and the pipeline is not saved. A step without
an id is named by its path in such messages: section, position and,
inside a container, the branch or list (`after/2/branch:0/1`).

A step saved without an id gets one: its plugin id and the smallest
number no node of the pipeline uses with it yet, per plugin
(`rewrite-1`, `transform-2`; a choice `choice-1`, a try `try-1`). It
keeps that id afterwards: moving it, into a container or On error
included, does not change it, and a step sent back without its id,
plugin and settings unchanged, keeps the one it had. Pipelines saved
before steps had ids were given theirs in step order by the same rule,
and an export made before then imports with the same ids.

Changing a step's id in the editor or on the canvas takes what reads
the step along: a later step's **Step output** source, a **Step
Output** condition of a choice or a catch, a `${steps.<id>…}` template
and a script's `steps["<id>"]` (or `steps.<id>`) all name the new id,
in the same change. It follows the id as you type, once it is a valid
id that no other node has and nothing names yet. Only a script's source
is searched for `steps.<id>`: other text that mentions it, a Respond
body say, is left as written. An id a script builds (`steps[name]`) is
not found, and neither is one written in an API or MCP update: they
change the step alone.

Saving the rename also takes the [pipeline tests](pipeline-tests.md)
along: a test's saved answer for a call the step made and its checks on
the step (called, outcome, summary, spy) name the new id, in this
pipeline's tests and in those of pipelines that call it. A test opened
in its own editor meanwhile is told the test changed when it saves. A
step given the id of a step you removed in the same save is the
exception: the tests keep naming the removed one by that id, and the
renamed step's stay on its old id, so their next run shows them for you
to fix.

A step's `description` is optional free text, at most 500 characters,
over several lines if you like, with no other control characters
("before step rewrite-1: description …" otherwise); several steps may
share one. It shows in the editor, the preview and the pipelines list,
travels with an export, and is not recorded on executions. Changing a
step's id or description does not change the step: a step whose plugin
is not installed can still be given another of either.

### Disabling a step

A step can be switched off without removing it: `enabled: false` on
the step, or the switch next to the step's trash can in the editor. A
disabled step does not run on traffic or in the preview, changes
nothing and makes the proxy hold no body for it; executions list it
with the outcome `disabled`. A pipeline whose steps are all disabled
still matches requests and records executions. Its settings are still
checked on save, so it can be switched back on as it is. `enabled` is
`true` or `false` ("before step rewrite-1: enabled must be true or
false" otherwise); a disabled step is stored with `enabled: false`, an
enabled one without the key. Like the id and description, switching a
step does not change it: a step whose plugin is not installed can be
disabled or enabled. A choice or a try can be disabled
the same way: nothing in it runs. A disabled Continue or Upstream is no
pivot: the Implementation then counts as own steps and, with nothing
else in it, makes no response.

## The sections

A pipeline's steps are in three sections, top to bottom, plus **On
error**:

- **Before** (`before`) runs on what the client sent, before the
  response is made. Its steps read and write the request and the
  [variables](#sources-targets-and-variables). A Configuration step
  stands here, or among the Implementation's own steps.
- **Implementation** (`implementation`) says where the response comes
  from: one **Continue** or **Upstream** step, or the pipeline's own
  steps, which make the response
  ([an implementation of its own](#an-implementation-of-its-own)).
  Never both.
- **After** (`after`) runs on the response, whichever made it: the
  upstream's, a [mock](mocks.md#pipelines-and-a-mocks-answer)'s, an
  inner pipeline's answer, or this pipeline's own Implementation. Its
  steps read the whole exchange and write the response and the
  variables.
- **On error** runs when an error reaches the pipeline that no
  [try](#choice-and-try) caught: a step that failed, or an upstream that
  could not be reached ([On error](#on-error)).

Continue and Upstream are the two **pivot** steps; neither has
settings:

- **Continue** (`type: continue`) runs the next matched pipeline,
  then whatever is behind it: the upstream, or the proxy's own 404 on a
  [site with no upstream](reverse-proxy.md#a-site-with-no-upstream).
  After runs on the response that comes back.
- **Upstream** (`type: upstream`) calls the site's upstream now,
  with the request as Before left it, and After runs on its response.
  Inner pipelines do not run: the matched pipelines end at this one. A
  save refuses it when the pipeline's host reaches only sites with no
  upstream; a site that loses its upstream later makes the step fail
  with `no_upstream`, which [On error](#on-error) can answer.

The section is a step's side: a step stores no direction, and moving a
step from Before to After in the editor makes it a response step. A
Rewrite, Transform or Script step works on its side's message; a step in
**On error** works on the side the error happened on. A step that writes
the response (a Response body, Response status or Response headers
target) stands in After or among the Implementation's own steps, never
in Before.

A pivot is the Implementation's only node, or the only step of a
**try** that is the Implementation's only node; an Upstream may also be
the only step of a [response cache](caching-and-store.md#the-response-cache)
there. A save refuses a pivot anywhere else (Before, After, On error, a
choice branch, a catch, beside another step in a try), naming the step
("before step next: Continue stands only in Implementation, alone (or
alone in a Try)"), and refuses own steps beside a pivot
("implementation step rewrite-1: Implementation holds either Continue
continue or its own steps, not both: move this node to Before or
After"). A try around the pivot catches what fails behind it: in an
inner pipeline, at the upstream, or in their After steps
([On error](#on-error)).

### Head phase and body phase

Within a section a step runs in the head phase, before any body is read,
unless it needs the body. A body step (a Transform body action, a Script
that reads the body) runs once the body is in, after every head step of
the section, the Implementation's included.

So a step listed after a body step does not always run after it. Where
it runs depends on what it reads and writes:

| A step placed after a body step | Runs |
|---------------------------------|------|
| Reads no body and writes only variables (a Set, a Script whose To rows all write variables or that has an empty To list) | After it, in the body phase, as the list says |
| Writes a variable the Upstream step reads | On the head, where the upstream is dialed |
| Any other head step (a Rewrite, a step that writes a header) | Before it, on the head; saving the pipeline warns |
| Writes a variable such a head step reads | On the head with that head step, so the head step still gets the value; the save warns about this step too |

A Call step counts as a body step there when the pipeline it calls works
on the body.

- **Variables only, in the body phase.** A Set that marks a file `done`
  after a Call whose callee posts the file's entries runs once the call
  is done.
- **A variable the Upstream step reads** is the exception to that: the
  step that writes it stays on the head.
- **A head step after a body step.** The warning reads "before step
  mark: it runs on the head, before step read listed above it, which
  runs in the body phase, so it sees nothing that step does".
- **A step that feeds such a head step.** Its warning reads "it stays on
  the head, before step read listed above it".

#### Where a Call step runs

A Call step resolves its inputs when it starts, on the head:

- A step above it that writes only variables and writes one of its
  inputs stays on the head with it, so the call gets the value (a Script
  that works out `company` between two Call steps, sent by the second as
  `${var.company}`).
- A Call whose input reads a body step's output, or a variable a body
  step writes, waits for that step and runs in the body phase, and so
  does the pipeline it calls, its Return included.

Saving is refused where that cannot work:

- when the called pipeline, or one it calls, has steps that work on the
  head (a header write, a Rewrite, the head check of a Validate API
  definition step), which a call made in the body phase would skip;
- when a head step below the Call or the Upstream step reads its result,
  which keeps the call on the head before its input exists.

#### Where a Call's placement works less well

Three cases work less well, because a Call step is placed without
looking at the pipeline it calls:

- **An input that reads another Call's result**
  (`${steps.verify.body}`). Such a Call always waits for the body, even
  when that other pipeline works only on the head, so saving can be
  refused although the call would have worked. Have the first Call write
  the value to a variable with a To row and read that variable instead.
  A step that copies the result into a variable does not help: it waits
  for the body too.
- **A variable a Call writes** counts as written on the head. When the
  pipeline it calls returns in the body phase, a step that reads that
  variable and stays on the head for a later Call reads it unset (saving
  warns that the step stays on the head). Read the result as the Call's
  output (`${steps.take.body}`) instead, which waits for it.
- **The check on head-only steps** runs when the calling pipeline is
  saved. A step that only the head runs added later to the called
  pipeline is skipped by a Call that waits for the body, until the
  calling pipeline is saved again; a called pipeline imported together
  with its caller is not checked on that import.

#### Validate API definition, Respond and Fail in the phases

A [Validate API
definition](plugin-validate_api.md#the-head-first-then-the-body) step is
the exception to the head-first order: it checks the request's or
response's head where it stands, before the head steps after it, and its
body once the body is in.

A Respond or Fail step runs where the steps before it are, the Before
steps counting as before the Implementation's:

- After a body step (or a Call step, which counts as one) it waits for
  the body too.
- With no body to wait for (a request without one, a `204`) it still
  answers or fails; only the body steps before it are skipped.
- A request that declares `Content-Length: 0` has a body, an empty one:
  its body steps run on it, and a Script reads `""`.
- When the proxy cannot hold the body, the body step before it fails
  first, unless the pipeline's **Over the limit** is **Bypass**
  ([When the body cannot be held](#when-the-body-cannot-be-held)).
- A Respond or Fail in Before answers at once: this pipeline's
  Implementation and After do not run, and the After steps of the outer
  pipelines do.

### An implementation of its own

An Implementation of the pipeline's own steps is a plain service: its
steps make the response and nothing is forwarded, not even on a site
with an upstream, and no inner pipeline runs. The response is what its
steps write to **Response body**, **Response status** and **Response
headers**. A [Script](plugin-script.md) writes what it returns there
by default (with its content type); one with an empty To list
(`targets: []`) writes nothing and keeps its outputs for the steps
after it. A [Request](plugin-request.md#as-the-response) or a
[Call pipeline](plugin-call.md#inputs-and-the-result) step writes there
only through its To rows. The status is `200` when no step set one. An
Implementation whose steps wrote nothing fails with `no_response`, which
[On error](#on-error) can answer; the editor notes, and a save warns,
when no step of the Implementation can make a response. A Call pipeline
step counts as one when the pipeline it calls is switched on and
answers itself, with a Respond in its Implementation say, since the
called steps run on this request. The response is
a pipeline answer (`answered_by: pipeline`). This pipeline's After runs
on it, a Respond's answer included, then the After steps of the
pipelines outside it. When a step of the Implementation reads the
request body, the body is read first.

### Pipelines saved before the sections

Pipelines once had two lists, On receive and On send, and a **Continue
Processing** switch. The upgrade wrote each one's lists into the
sections and its pivot into Implementation:

| Before the upgrade | Before | Implementation | After |
|--------------------|--------|----------------|-------|
| Continue Processing on | On receive | **Continue** | On send |
| Continue Processing off, on a site with an upstream (or the forward proxy) | On receive | **Upstream** | On send |
| Continue Processing off, on a site with no upstream | (empty) | On receive, its own steps | On send |

A called pipeline needs no row of its own: a [Call](plugin-call.md)
skips its Continue or Upstream, as a call did with the old lists.

No stored pipeline changed what it does, with three exceptions: the
After steps of matched pipelines now run inner first
([how pipelines nest](#how-pipelines-nest)); an On error that does not
answer passes the error on ([On error](#on-error)); and a pipeline on a
site with no upstream whose steps answered only some requests fails the
others with `no_response` instead of the proxy's 404 (add a Respond for
them, or make its Implementation a Continue). An export made before the
sections imports the same way, and the import's check says which
pipelines it converted and by which row. Pipelines older still, with a
direction on each step, had their request steps put in On receive and
their response steps in On send, in order, each with **On failure: Go
on**, so they behave as they did ([when a step fails](#when-a-step-fails)).

## Choice and try

Two kinds of node group steps inside a section or On error, and may
hold each other. A third, the **cache**, keeps what its steps produce
for later requests ([cache containers](caching-and-store.md#cache-containers)).

A **choice** runs one of its branches. Each branch has **When**
conditions and steps, and, behind its own **Id & description** toggle,
an optional id (a [slug](#step-ids) no other branch of the choice has,
shown after "Branch N") and description. The description titles the
branch's lane on the canvas, and a run's record names the branch it
took by its description, else its id. The first branch whose
conditions all hold runs, else the **Otherwise** steps, if any; the
steps after the choice run either way. A new branch starts with no
condition: pick one from **Add condition...**. In the editor a branch's
conditions sit in a framed **When** box and its steps under **Then
run** (a catch's under **Run**); the branches and **Otherwise** sit
under the choice's **Configuration** toggle, and each folds on its own
chevron to a line that counts what it holds.

Branch conditions are the pipeline's head [conditions](#conditions),
without the body ones (read a body value into a variable with a body
step and branch on the variable), plus seven of their own. A **Request
Headers** condition reads the request's headers on either side and in
On error too; to branch on what came back, use **Response Header**.

| Condition | Holds when | Example |
|-----------|-----------|---------|
| **Variable** | a [variable](#sources-targets-and-variables), or with a **Path** a value inside it, `equals`, `not_equals`, `contains` or matches (`regex`) a value, `exists`, or is there and `not_empty` (not `""`, `[]` or `{}`); one that is not text is compared as its JSON | `{type: var, name: order, path: customer.tier, operator: equals, value: gold}` |
| **Step Output** | an earlier step's [output](#step-outputs), with a **Key** (a header, a named output) or a **Path** inside it, with the operators of a variable; a step that did not run is absent | `{type: step, id: lookup, output: body, path: items, operator: not_empty}` |
| **Input** | in a called pipeline, an [input](plugin-call.md#inputs-and-the-result) its Call step passed, or in a wrapper after its Continue, an [inner parameter](#inner-parameters); with an optional **Path**, with the operators of a variable; an input not passed is absent | `{type: input, name: skip_details, operator: equals, value: "true"}` |
| **Context** | a [context](#context) value a pipeline around this one (or this one) wrote, with an optional **Path**, with the operators of a variable; a value not written is absent | `{type: context, name: request_id, operator: exists}` |
| **Response Status** | in After, in a catch of the try around the pivot, or in On error: the status `equals` one, is `in_list` (`"400, 404"`), in a `class` (`5xx`) or a `range` (`500-599`) | `{type: response_status, operator: class, value: 5xx}` |
| **Response Header** | in After, in a catch of the try around the pivot, or in On error: a response header, named in any case, `equals`, `not_equals`, `contains` or matches (`regex`) a value, or `exists`; a header sent more than once is its values joined with `, ` | `{type: response_header, name: content-type, operator: contains, value: xml}` |
| **Error** | in a catch or On error: the error's `type`, `message`, `status`, `target`, `step_id` or `attempt`; with `outputs` and a `key`, a value the failed step's To rows selected ([Request](plugin-request.md#statuses-errors-and-retries)); `step`, `request` or `response` with an optional `path` ([the error's details](#the-errors-details)); or `cause`, the error an On error was handling when it failed itself, with a `path` (`type`, `response.status`; without one only `exists` and `not_empty`). The operators are a variable's | `{type: error, name: response, path: status, operator: equals, value: "429"}` |

`negate: true` inverts any of them. A response status or response
header condition in Before or among the Implementation's own steps is
refused on save. They and an error condition never hold where there is
no response or no error, so in On error, for an error on the request
side (the upstream never answered), a response condition does not hold.

The branch is decided when the choice is first reached and kept for the
exchange, so a body step inside a branch runs in the branch the head
phase chose. A choice after a body step (a Validate JSON, a Transform or
Script on the body, a Request reading or writing it), at any depth
before it in the section, **waits for the body**, as a Respond or Fail
after a body step does: it is decided once those body steps have run,
so it sees the variables they wrote, and everything in its branches runs
in the body phase. A step there that reads no body and writes only
variables (a Script whose source never names `req.body` and whose result
and outputs go to variables, a Transform into a variable, a Request whose
To rows all write variables) runs in the body phase too. A step that
only works on the head (a Rewrite, a Configuration) is refused there on
save: move it before the body step, or write the header with a
Transform. When the proxy does not hold the body, such a choice still
decides in a pipeline set to Bypass, with the skipped body steps'
variables unset; in one set to Refuse the body step before it fails
first. A section with a choice that waits holds its body rather than
streaming it. In On error a choice never waits: On error runs in the
one phase of the error.

```yaml
- type: choice
  id: choice-1
  branches:
    - when:
        - type: headers
          name: X-Tier
          operator: equals
          value: gold
      steps:
        - plugin: rewrite
          configuration:
            rewrites:
              - type: rewrite_host
                target_host: gold.example.com
  otherwise: []
```

A **try** runs its steps and catches their failures. Each **catch** has
**Errors**, the [error types](#when-a-step-fails) it takes (none, or
`*`, takes any), optional **When** conditions, its own steps, and
**Then**: **Go on** (`continue`), the steps after the try run, or
**Propagate** (`propagate`), the error goes on to the enclosing try,
else On error, once the catch's steps have run. The first catch that
takes the error runs; inside it the error reads as `${error.type}`,
`${error.message}`, `${error.status}`, `${error.target}`,
`${error.step_id}` and `${error.attempt}`, with
[its details](#the-errors-details) (`${error.step.id}`,
`${error.response.status}`, …), as the **Error** source of a step and
as `err` in a Script. A failure inside a catch goes to the enclosing
try, never to a sibling catch. A catch may answer with a
[Respond](plugin-respond.md) step.

```yaml
- type: try
  id: try-1
  steps:
    - plugin: script
      configuration:
        source: return json.encode(json.decode(req.body))
  catches:
    - errors:
        - script_error
      then: continue
      steps:
        - plugin: rewrite
          configuration:
            rewrites:
              - type: headers
                set:
                  X-Body-Invalid: "1"
```

A choice is refused on save without a branch, a branch without a
condition, a try without a catch and a catch whose **Then** is not
`continue` or `propagate`. Their outcomes are recorded like a step's:
the branch a choice took, the catch that caught.

## Throttle and circuit breaker

Two more containers spare the systems a pipeline calls. They hold steps
like a try does, and act on the outbound calls of the
[Request](plugin-request.md) steps inside them: in their own steps, at
any depth, and in the pipelines those steps [call](plugin-call.md) or
loop over with [For each](plugin-for_each.md). A step inside that calls
nothing runs as it would anywhere else. Neither holds the Upstream step.

A **throttle** makes those calls take turns:

- **Calls** per **Period (ms)** (`calls` and `per_ms`): no window of
  that length sees more calls start, whatever window the partner counts
  in.
- **Max at a time** (`max_concurrent`): calls out at the same time.
- **Max wait (ms)** (`max_wait_ms`, 10 s by default): how long a call
  waits for its turn. One that gets none in time, or before the step's own time
  runs out, fails `throttled` and is never sent.

A throttle needs calls per window, a cap at once, or both. Calls wait in
the order they came. Every retry and every redirect is a call of its
own, so a step's retries wait their turn instead of adding to a burst.
A partner's `Retry-After` is not the throttle's: the
[Request](plugin-request.md#statuses-errors-and-retries) step waits it
out before its own next attempt.

A **circuit breaker** stops calling a system that keeps failing:

- **Failures** (`failures`, 5 by default): failed calls in a row that open
  the circuit. **Counts as a failure** (`on`) lists what fails a call:
  `5xx`, `4xx`, `connection`, `timeout`, `unavailable` and `tls`;
  `5xx`, `connection` and `timeout` by default. Any other answer is a
  success and starts the count again.
- **Open for (ms)** (`open_ms`, 30 s by default): while it is open,
  every call fails `circuit_open` at once and nothing is sent.
- **Trial calls** (`trial_calls`, 1 by default): when the time is up, that
  many calls go through. A trial that succeeds closes the circuit; one
  that fails opens it again.

Containers with the same **name** share their count and their state
across the tenant's pipelines, so every pipeline that calls a partner
can sit inside a throttle named for it and the partner sees one limit.
A container without a name counts its own calls; the **Name** field
suggests the names in use ([What a field suggests](#what-a-field-suggests)).
The count is kept in
memory on each proxy instance: with two instances, each allows the full
limit (set half of it on each), and a restart starts it again. When a
circuit opens, half-opens or closes, the proxy logs it, a warning when
it opens.

Put the breaker outside the throttle, and a try around them to answer
when they refuse: a catch for `circuit_open` or `throttled` can say "try
again later" or keep the work for later. With nothing catching them,
a throttle's refusal answers 429 and an open circuit's 503, both with a
`Retry-After` header that tells the client when to try again: when the
oldest call leaves a full window, when the circuit's open time ends, or
a second when a cap at once is full and no turn frees at a known time.

```yaml
- type: try
  id: post-invoice
  steps:
    - type: around
      plugin: circuit_breaker
      id: erp-breaker
      configuration:
        name: erp
        failures: 5
        open_ms: 60000
      steps:
        - type: around
          plugin: throttle
          id: erp-throttle
          configuration:
            name: erp
            max_concurrent: 5
          steps:
            - plugin: request
              id: post
              configuration:
                method: POST
                url: https://erp.example.com/postings
  catches:
    - errors:
        - circuit_open
        - throttled
      then: continue
      steps:
        - plugin: respond
          configuration:
            status: 503
            body: The ERP is busy; try again later.
```

### Around the rest of the exchange

The containers above guard the calls of the steps inside them. To guard
a whole exchange instead, the partner behind the Implementation, add a
[Throttle](plugin-throttle.md) or
[Circuit breaker](plugin-circuit_breaker.md) step to Before. It takes
the same settings as the container, and the editor adds its **Close**
to After with it: everything between the two runs inside the turn.
Steps and containers with the same name share their count, so a partner
reached through a whole exchange and through a Request step elsewhere
sees one limit.

A third step pairs with a Close the same way: the
[Response cache step](plugin-response_cache.md),
whose hit answers and skips to After below its Close.

## When a step fails

A step fails when its plugin reports an error, raises, returns what its
contract does not allow, writes where its side may not, or runs past
its time. Each failure has a **type**:

| Type | Raised by |
|------|-----------|
| `timeout` | a step that ran past its **Timeout** |
| `deadline` | a step that ran past, or started after, the pipeline's [deadline](#timeouts-and-the-deadline) |
| `script_error` | a Script that raised an error or went over its memory limit |
| `invalid_result` | a step whose result its target cannot take (a Script returning a table for a header) |
| `write_refused` | a step that wrote where its side may not, or a Rewrite whose path would hold a `.` or `..` segment |
| `no_response` | an [implementation of its own](#an-implementation-of-its-own) whose steps made no response |
| `no_upstream` | an [Upstream](#the-sections) step on a site that has no upstream any more |
| `unsupported_encoding` | a [Request](plugin-request.md#as-the-response) step whose response is coded other than gzip or deflate, or does not decode |
| `crashed` | a plugin that raised |
| `memory_limit` | a body step that passed its [memory limit](#body-size) (status 500), or for which the proxy had no memory to spare (status 503 with a `Retry-After` for a request, 502 for a response) |
| `body_too_large` | a body step whose body is over the tenant's cap or the pipeline's [body limit](#body-size), or that left one over it, when the pipeline refuses, or whose bodies could never fit the proxy's [memory bound](#body-size) (status 413 for a request body, 502 for a response body) |
| `body_unavailable` | a body step whose body the proxy could not hold for another reason (body transformations off, a coding it cannot decode, an event stream, a 206, no room) when the pipeline refuses (status 503 for a request body the proxy had no room for, 502 otherwise); see [When the body cannot be held](#when-the-body-cannot-be-held) |
| `malformed_body` | a [streamed](#streaming-the-body) Script whose JSON array or XML document broke off or stopped parsing after part of it went out |
| `not_found`, `depth_exceeded` | a [Call pipeline](plugin-call.md) step (a pipeline that does not exist or is disabled, calls nested too deep), or a [Request](plugin-request.md) step |
| `input_error` | a Call step's input that could not be read or converted, or a wrapper's [inner parameter](#inner-parameters) an endpoint left missing or of the wrong type |
| `not_configured`, `invalid_config` | a step that leaves a setting to a [Configuration step](#plugin-settings) when none that ran before it set a required one, or set a value its plugin refuses |
| `missing_value`, `unreadable_value` | a [Set](plugin-set.md) step whose From row, without **If missing**, has nothing to read, or reads a body that is not JSON or a path through a value that is not an object |
| `invalid_items`, `too_many_items`, `no_items` | a [For each](plugin-for_each.md) step |
| `async_full`, `no_client` | an [Async](plugin-async.md) step (no free slot for the run, no client to make it as) |
| `validation` | a [Validate JSON](plugin-validate.md) step whose body did not match its schema, was not JSON or could not be held |
| `store_…` | a [Store](plugin-store.md) step (`store_key_not_found`, `store_key_exists`, `store_unavailable` and others) |
| `connection`, `tls`, `timeout`, `unavailable`, `blocked` | an [upstream failure](#on-error), or a Request step's call |
| `response_too_large` | a step's call to a service answered with more than the step reads, 16 MiB unless the step says otherwise (a [Request](plugin-request.md) step, a queue step's receive) |
| `http_status` | a Request step whose call answered a status it does not count as success |
| `invalid_request` | a Request step whose call was refused before sending (a line break in a header, a `..` segment or userinfo in the URL) |
| `throttled`, `circuit_open` | a call or an exchange that a [throttle or circuit breaker](#throttle-and-circuit-breaker) refused; nothing was sent (status 429 for `throttled`, 503 for `circuit_open`, each with `Retry-After`) |
| `cache_miss` | a [Response cache step](plugin-response_cache.md) with **On miss** set to **Fail** that found no stored response; nothing was sent (status 504) |
| `forward_pipeline_failed` | a Request step whose call a forward-side pipeline failed |
| `auth_failed` | an [Authorize](plugin-authorize.md) step, or a Request step with [Authorize](plugin-request.md#authorizing-the-call-with-an-auth-profile), that found no enabled auth profile for the URL or could not get its token; nothing was sent |
| `unresolved_variable` | a step whose [tenant variable](#tenant-variables-and-secrets) reference has no value, names a variable of the other kind, or would send a secret to the client |
| `pipelines_unavailable` | not a step: the proxy could not read the tenant's pipelines and had none loaded yet, so it refused the request with 503 |
| `pipelines_off` | not a step: [Pipelines is off](tenant-settings.md#features), and the pipeline or API checks access: refused with 503 |
| any slug you choose | a [Fail](plugin-fail.md) step (`failed` when it names none) |

What follows is the step's **On failure** (`on_error` in the stored
step), in the editor **on failure: fail** or **on failure: go on**:

- **Fail**, the default: its side stops. The nearest enclosing try
  whose catch takes the error handles it; with none, the pipeline's
  [On error](#on-error) does. When nothing answers the error, the
  exchange **fails closed**: the request is not forwarded (or the
  response is not returned), and the client gets the
  [error answer](#the-error-answer). The execution records the step,
  the type and the message, whatever the answer shows.
- **Go on** (`on_error: continue`): the failure is recorded, the
  message stays as it was before the step, and the steps after it run.
  A new [Set](plugin-set.md) step starts with it, since its failure is
  a value that is not there: one added in the editor or on the canvas,
  typed in the Text layout without `on_error`, or added by the assistant
  or the MCP tools. One that fails says `on_error: fail` in the Text
  layout. A pipeline imported, or written through the API, keeps what it
  carries: a step there without `on_error` fails.
  This is the step's error policy, not the [Continue](#the-sections)
  step.

When the response head has already gone to the client (a long response
streamed without a body step), there is nothing to answer with: the
connection is closed (HTTP/1.1) or the stream reset (HTTP/2), and the
error is recorded the same way.

Every failure is in the pipeline's [execution](#executions). The
proxy's log records it at the pipeline's **Log failures** level
(`failure_log_level`, beside **Over the limit** in the editor): **Off**,
**Debug** (the default, so only the debug log has it), **Info**,
**Warning** or **Error**. The line names the tenant, the pipeline, the
step and the type, never a body. An On error that fails, or does not
answer, is logged at its own pipeline's level. A step that crashed (its
plugin raised or exited) points at a fault of the proxy and is logged
as an error whatever the level. A preview logs its failures at Debug.

### The error answer

A failure that no try and no On error answers is answered with an error
in the [OData](https://docs.oasis-open.org/odata/odata-json-format/v4.01/odata-json-format-v4.01.html#sec_ErrorResponse)
format, with `Content-Language: en`:

```json
{"error": {"code": "http_status",
           "message": "The upstream answered 404 Not Found.",
           "innererror": {"request_id": "0199f0c4-7a10-7c3e-9d2b-3f2a1c9e4b11",
                          "innererror": {"code": "ORDER_NOT_FOUND", "status": 404}}}}
```

- `code` is the error's [type](#when-a-step-fails), or the one a Fail
  step or a script's [`fail(...)`](plugin-script.md#failing-on-purpose)
  gives.
- `target`, only when a [Fail](plugin-fail.md) step's **Error target**
  resolved to text, is what in the request the error is about (`q`). It
  never names a pipeline, a step or a URL.
- `message` is a Fail step's or a script's `fail(...)` message, written
  for the client, at every level. For any other error it is a fixed
  sentence per type that names nothing internal, unless the tenant's
  detail level is raised (below).
- `innererror` starts with `request_id`, the id the
  [**Monitor**](app:/monitor?monitor_tab=http) shows for the exchange, for
  a client to quote to support. When an On error (or a catch) failed while
  handling another error, the next level is that error, with its own
  `code` and `message`. When the innermost error is a Request step's call
  that answered an error status (`http_status`), the last level is the
  upstream's own error code and status. The code is read from the body's
  `error.code`, else its `error.status`, else a Problem Details `type`
  or `title`; otherwise it is the status in words, `NOT_FOUND` or
  `SERVICE_UNAVAILABLE`.

The status is the one a Fail step or `fail(...)` sets (one that gives
none, or a 1xx, 204, 205 or 304, which cannot carry the answer, gives
500); for `http_status`, the upstream's status when it is a 4xx (404
stays 404, the client's problem), else 502; 413 for a request body over
a [body limit](#body-size) and 502 for a response body over one; 503 for
a request body the proxy had no room to hold, with a `Retry-After`
header; 429 for
`throttled` and 503 for `circuit_open`, with a `Retry-After` header; 503
for `pipelines_unavailable` and `pipelines_off`; for `validation`, a Validate JSON or Validate
API step's own status (400 on a request, 404 or 405 for a path or method
the API definition lacks, 502 on a response). Every other error answers
by who failed:

| Status | When | Types |
|---|---|---|
| 500 | the pipeline failed itself | `script_error`, `crashed`, `invalid_result`, `write_refused`, `memory_limit` when a step passed its own memory limit, `not_configured`, `invalid_config`, `unresolved_variable`, `input_error`, `missing_value`, `unreadable_value`, `depth_exceeded`, `not_found`, `invalid_request`, `blocked`, `failed`, `no_response`, `invalid_items`, `no_items`, `too_many_items`, `no_client`, `resource_not_found`, `resource_error` and the store errors |
| 503 | nothing was available to serve it | `unavailable`, `store_unavailable`, `async_full`, and `memory_limit` when the proxy had no memory to spare for a request's step (with a `Retry-After`) |
| 504 | the upstream or the pipeline ran out of time | `timeout`, `deadline` |
| 502 | the upstream failed or answered badly | `connection`, `tls`, `response_too_large`, `auth_failed`, `no_upstream`, a response body the proxy could not read, `memory_limit` when the proxy had no memory to spare for a response's step, and a type a plugin raises of its own (a Camel step's `operation_failed`) |

The tenant's **Pipeline error detail**, on the **Resilience** card of the
[**Settings**](app:/tenants/{tenant}?tenants_tab=settings) section,
decides what else the answer names ([Protocol](tenant-settings.md#protocol)),
unless a [Configuration](#the-configuration-plugin) step that ran before
the failing step set its **Error answer detail**, which replaces it for
the exchange:

| Level | Adds |
|---|---|
| **None** (default) | nothing: the code, a fixed message, the request id and the upstream's code and status |
| **Pipeline** | the pipeline and the step (`id`, `plugin`) that raised each error, and the error's own message (`the call answered 404`) |
| **Full** | also the call a Request step made (`method`, `url`) and the upstream's own message |

At **Pipeline**:

```json
{"error": {"code": "http_status", "message": "the call answered 404",
           "innererror": {"request_id": "0199f0c4-…",
                          "pipeline": "orders · get order",
                          "step": {"id": "get-order", "plugin": "request"},
                          "innererror": {"code": "ORDER_NOT_FOUND", "status": 404}}}}
```

At **Full** the first level also holds
`"request": {"method": "GET", "url": "https://api.example.com:443/v2/orders/A-1001"}`
and the upstream's level its `"message": "Order not found."`. A step in
a called pipeline is named as the callee's.

At every level, the answer never holds the upstream's body (only its
error code and, at Full, its message), any response header, or the
request's headers or body. A secret in the call's URL shows as its
reference, `{{secret.NAME}}`, never its value. Each code, the target
and each pipeline or step name is cut at 256 bytes, each message at
1,024 and the URL at 2,048, ending in `…`.

A client of XML gets the same in OData's XML form, as `application/xml`
(or `text/xml`):

```xml
<?xml version="1.0" encoding="UTF-8"?><error xmlns="http://docs.oasis-open.org/odata/ns/metadata"><code>http_status</code><message>The upstream answered 404 Not Found.</message><innererror><request_id>…</request_id><innererror><code>ORDER_NOT_FOUND</code><status>404</status></innererror></innererror></error>
```

The proxy answers in the kind of the message that failed (the
response's in After, the request's in Before) when the client takes it:
its `Accept` is absent, ends in `*/*` as a browser's does, or names that
kind or no JSON or XML type at all. Otherwise it answers in the first
JSON or XML type the `Accept` asks for, and with neither, in JSON.
`application/xhtml+xml` in a browser's `Accept` asks for pages, not XML,
and does not count. A vendor type such as `application/vnd.api+json` gets
the plain JSON type, since the body follows no vendor's schema. A HEAD
request gets the status and headers without the body. The
[preview](#previewing-against-the-recorded-exchange) shows the same answer at the tenant's
level, with `"preview"` as the request id.

A streamed request body whose step fails before the response gets this
answer on HTTP/1.1; on HTTP/2 the stream is reset, as for a failure after
the response head.

## On error

**On error** runs when an error reaches the pipeline that no try caught,
with the error readable as in a catch. A failure on the request side
goes to the failing pipeline's On error. A failure on the response side
(in an After step, in an inner pipeline or at the upstream) first
surfaces at the next outer pipeline's pivot: a **try** whose only step
is that pipeline's Continue catches it there, and its catch runs as the
start of that pipeline's response side. The catch's answer, or the
response as it stands when the catch goes on, feeds that pipeline's
After and the pipelines further out.

What no try catches goes to On error, the failing pipeline's first and
then outward, pipeline by pipeline:

- an On error that answers ends it: its answer is the response, and the
  response sides of the pipelines outside it run on the answer (never
  its own);
- an On error that finishes without answering passes the same error to
  the next outer pipeline's. Each reads its own pipeline's variables, so
  an inner pipeline that works out part of the answer (its own status or
  codes) and leaves the rest to a shared On error further out hands it
  over in an [inner parameter](#inner-parameters) the outer pipeline
  declares;
- an On error that fails passes its own error on, with the one it was
  handling as `${error.cause.type}` (`err.cause` in a script, an
  **Error** condition `{name: cause, path: type}` in a branch).

The exchange fails closed only when no On error answers. The execution
records every pipeline whose On error ran (`handlers`, in order) and the
one that answered (`handled_by`, empty when none did).

On error runs in the phase the error happened in, the request head or
body, the response head or body. A [Respond](plugin-respond.md) and a
[Fail](plugin-fail.md) step run there whichever phase it is, and so
does a step that reads no body and writes only variables (as in a
[choice that waits](#choice-and-try)). Any other step that cannot run in
that phase is skipped (`not_in_phase`).

On error answers with a [Respond](plugin-respond.md) step, for example
a `503` whose body names `${error.type}`, or `status: ${error.status}`.
When it does not answer, its other steps still run (to set a variable,
say) and the error goes on outward.

**What can arrive.** The editor lists in On error the error types that
can reach it from this pipeline's Before, Implementation and After:
each type with the steps that raise it and the status the client gets
when nothing answers (429 for `throttled` and a Rate limit's
`rate_limited`, 503 for `circuit_open`, an
upstream 4xx as it is for `http_status`, a Fail step's own status, else
the type's: 500, 502, 503 or 504, as in [The error answer](#the-error-answer)). The list follows the settings: a Store get with a default
cannot miss, a Request step with authorize can fail with `auth_failed`,
a Throttle or Circuit breaker step that skips to After on a refusal
raises nothing, and a [Script](plugin-script.md) lists the types its
`fail("…")` calls name. A try whose catch takes a type for sure (it
names the type or none, has no conditions and does not propagate)
removes it from the list; a step whose On failure goes on raises
nothing. Steps that may fail with types their settings do not show (a
Call, a For each that calls a pipeline, a script whose `fail` type is
computed) are listed apart, and any step can also fail with `crashed`
or `timeout` (`deadline` when the pipeline has one). A type that a
branch of a Choice in On error already names is marked handled.

**Add a Choice per error** adds to On error a Choice with one branch per
listed type not handled yet, each with an **Error** condition on that
type and no steps. When On error already holds a Choice that switches on
error types, the button adds branches for the new types to it instead,
and never removes one. Each type not handled yet also has a **+ branch**
button on its own row, which adds the branch for that type alone: to
that Choice, or, before there is one, as a new Choice holding just that
branch.

**Possible responses.** The editor lists, for the pipeline as a whole,
the statuses the client may get for a request this pipeline takes: at
the end of the **Pipeline** panel the pipeline's card opens, after
Triggers and API, and at the end of the Details column in the Parallel
layout. Every status is listed, none folded away. They are worked out
from the settings, nothing run, in three groups, this pipeline's first:

- **This pipeline**: each status its steps answer with and which steps
  do, in any section (a [Respond](plugin-respond.md)'s status, 200 when
  it sets none; a Rate limit, Throttle or Circuit breaker that skips to
  After on a refusal answers 429 or 503; Serve API definition answers
  200; a [Script](plugin-script.md) the statuses its `outputs.status =
  …` lines set); **any** for the upstream's own status, or what the
  pipelines inside a Continue answer; the steps whose status is only
  known when they run (a Respond whose status is a template, a script,
  a step whose To list writes **Response status**); and the status an
  error nothing answers gets, with its types, as the On error list
  shows them. When On error holds a step that answers, those statuses
  apply only when it does not.
- **Outer pipeline** *name*, one group for each pipeline with a Continue
  that can wrap this one, outermost first: the statuses its own steps
  answer with (a Respond in its Before answers before this pipeline runs,
  one in its After replaces this pipeline's answer) and its errors'
  statuses. **may wrap** marks one that takes only some of this
  pipeline's requests (a header, query or pattern condition decides).
- **The proxy, before any step**: what the proxy answers itself. On a
  [reverse site](reverse-proxy.md) that signs clients in, 401 when the
  sign-in fails or is missing, 403 for a signed-in user outside its
  allowed networks and 429 for too many failed sign-ins; 429 for a
  client's [usage plan](usage-plans.md) over its rate or quota; 403
  when the pipeline's access block refuses the client; 404 on a site
  with no upstream when no pipeline answers; 503 while the database is
  down when the tenant refuses then. A pipeline also takes the forward
  proxy's requests for its host, so 407 when the proxy sign-in fails and
  429 for the client's usage plan are always listed. A disabled site
  answers every request with 421 and adds nothing. The limits every request meets (a malformed
  request, one too large or too slow) are left out.

Click a step of this pipeline to bring it into view. The outer
pipelines' and the proxy's groups follow the saved pipelines and
settings, read when the editor opens; this pipeline's follows the draft.

**One handler for many pipelines.** A pipeline that matches first, with
a Continue, wraps every pipeline after it on the same host. Put its
Continue in a try with a catch that builds the error body from `err`
(the type, the status and [the error's details](#the-errors-details))
and answers with it: every failure inside, on the head or the body,
gets that answer. Its On error is the last resort for what is left.

### The error's details

Besides its type, message and status, the error names what failed:

| Field | When | What it holds |
|---|---|---|
| `step` | any step's failure | `id`, `plugin`, `description`, `pipeline_id`, `pipeline_name` of the step that failed; a failure inside a [called pipeline](plugin-call.md) names the called pipeline's step |
| `request` | a [Request](plugin-request.md) step's failure | the call: `method`, `url` (scheme, host, port and path: `https://api.example.com:443/v2/orders`) and `query` (the parameters by name); a [secret](#tenant-variables-and-secrets) in them is its reference, never the value |
| `answer` | a step's failure, in a catch or On error | the [error answer](#the-error-answer) the client would get if nothing answered, at the exchange's [detail level](#the-error-answer): `status`, `content_type`, `body`; empty for an upstream failure; never recorded |
| `response` | a Request step's `http_status` failure | the response that failed it: `status`, `headers` (lower-case names), `content_type`, `body` (JSON when it parses, else text; at most the tenant's body inspection cap and 1 MiB, `body_truncated` true when it was cut; left out when it is not text, with `body_binary` true) and `exchange_id`, the call's own exchange |

A template reads each whole or at a dot path inside it,
`${error.step.pipeline_name}`, `${error.request.url}`,
`${error.response.body.error.message}`; a Script reads `err.step`,
`err.request` and `err.response`; an **Error** condition takes the field
and a **Path**. A recorded execution redacts them as the exchange's
own would be (the query by the tenant's query parameters, the response
headers as headers, the body by the body patterns) and cuts a body over
64 KiB. A template that writes them into a header or a body sends them
unredacted: redaction applies to what is recorded, so
`${error.response.headers.set-cookie}` or a whole `${error.response}`
goes to the client as the service sent it. Pick the fields an answer
needs. A service may echo the request back (an error page, a `Location`
quoting the URL), so send a credential in a header rather than the URL,
and copy `${error.response.body}` into an answer only where what the
service said may reach the client.

**Starting from the default answer.** `error.answer` lets a catch or On
error send the answer the client would get anyway, or a changed one,
without building it again. This Respond sends it as it is:

```yaml
- plugin: respond
  configuration:
    status: ${error.answer.status}
    content_type: ${error.answer.content_type}
    body: ${error.answer.body}
```

A Script can decode `err.answer.body`, add a field of your own API to
it and answer with the result. The answer follows the tenant's
[detail level](#the-error-answer) and the client's `Accept`, so take
the content type from `${error.answer.content_type}` rather than
writing one. An upstream failure has no `answer`: the proxy answers
that itself.

An **upstream failure** reaches On error too: the upstream could not be
reached, reset the request or closed its connection before answering
(`connection`), its TLS handshake failed (`tls`), it gave no response
head in time (`timeout`), the proxy had no connection to give the
request (`unavailable`, the pool or the handshake limit was full) or
the proxy refused the address (`blocked`: a private, loopback,
link-local or metadata address the SSRF guard does not allow; see
[Blocked upstream addresses](blocked-upstream-addresses.md#which-addresses-are-refused)).
On error runs from the last matched pipeline, in the response phase,
with `${error.status}` the status the proxy would answer with (500,
502, 503 or 504). When it answers, on HTTP/1.1 and HTTP/2 alike, the client gets
its answer instead of the proxy's error; when it does not, the proxy
answers as usual. Only a failure before the response head reached the
client can be answered: once the head is out, a failing upstream ends
the response. In the [monitor](app:/monitor?monitor_tab=http) the
exchange shows the pipeline's answer and still says how the upstream
failed.

An upstream that sends no response head within the tenant's **read
timeout** (or a matched pipeline's timeout override), counted from when
the client finished sending its request, fails with `timeout` on every
protocol: HTTP/1.1, HTTP/2 to an HTTP/2 upstream, and HTTP/2 through the
bridge to an HTTP/1.1 upstream. Without an On error that answers, the
client gets `504`. An upstream that holds the head longer on purpose (a
long poll) needs a longer read timeout.

An upstream that answers is not a failure, whatever its status: a `404`
or a `500` is a response, and the After steps run on it. To treat a
status as an error, put a [choice](#choice-and-try) in After with a
**Response Status** condition (class `5xx`, say) and a
[Fail](plugin-fail.md) step inside it, with the type and status you
want; it then reaches On error like any other error. A Respond step in
that branch replaces the response without going through On error.

In the monitor's [HTTP](app:/monitor?monitor_tab=http) tab an exchange
whose On error ran carries an **On error** badge (**On error ran** when
it did not answer), and the **On error** filter lists them; whether the
upstream failed, was not called or had its response replaced is a
[badge and filter of its own](recording.md#what-happened-to-the-upstream).
The execution names the pipeline and the step that answered and, when On
error handled an error, the pipeline whose On error did.

## Timeouts and the deadline

A step has a **Timeout** (`timeout_ms`, 1 to 600000 ms, 10000 when
left out), and every step is stopped when it runs out of time. How it
is stopped decides what happens next:

- A **Script**, **Call**, **For each** or **Request** step, and a
  JavaScript, Lua 5.4, WebAssembly module, Camel, Anypoint MQ or Amazon
  SQS step, stops itself
  and fails with `timeout` like any other failure: its **On failure**
  policy applies, a Try's catch can take it and On error can answer it.
  A step that works on a body larger than 64 KiB is stopped the same way.
- Any other step (Set, Validate JSON, Transform, Store, a plugin of your own)
  is stopped by ending the process that runs the pipeline's steps, so
  the whole request fails with `timeout` naming the step: its **On
  failure** policy, a Try and On error do not run, the client gets the
  error answer, and the recording shows the failure with the step's name
  but not the outcomes of the steps before it. Give such a step a
  timeout that its work can keep.

Streaming body filters have no timeout.

The [**Metrics**](app:/monitor?monitor_tab=metrics) tab counts both
kinds per pipeline: the **Timeouts** column of its **Per pipeline**
table, and the **Step timeouts** table under it, which names each step
and says whether it was killed or stopped itself
([the cards](monitor-tabs.md#the-cards)).

A pipeline has a **Deadline** (`deadline_ms`, 1 to 600000 ms, 10000 by
default): a budget of step time for the whole exchange. Every step's
time, in every phase, comes off it; the time spent waiting for the
upstream does not. A step gets the smaller of its timeout and the budget
left, and a step that would start with nothing left fails with
`deadline` without running. A pipeline it calls runs on the caller's
budget. On error has a budget of the same size of its own, so an error
caused by a spent budget can still be answered.

## Sources, targets and variables

A [Set](plugin-set.md) or [Transform](#from-and-to) step reads a value
from a **source** and writes it to a **target**; a
[Script](plugin-script.md) step reads the whole exchange and writes one
target; a [Request](plugin-request.md) step writes a list of them, one
per thing its call returned. Through the API or an import, a Transform
or Script step may also give its target as a one-row list,
`targets: [{output: body, to: <location>}]`. All of them name places of
the exchange the same way, as a kind and, where the kind needs one, a
name or a JSON path:

| Kind | Where | Stored as |
|------|-------|-----------|
| Query parameter | a parameter of the request's query, by name; without a name, all of them | `{in: query, name: page}` |
| Request header, Response header | a header, by name, whatever its case; without a name, all of them | `{in: request_headers, name: X-User-Id}` |
| Request body, Response body | the whole body, or the JSON value at a path such as `user.id` | `{in: response_body, path: user.id}` |
| Variable | a variable of this pipeline, by name, with an optional `path` inside it | `{in: vars, name: order, path: items}` |
| Response status | the response's status code, a number of 100 to 599 | `{in: response_status}` |
| Error | in a catch or On error, the error handled: `type`, `message`, `status`, `target`, `step_id` or `attempt`; read only | `{in: error, name: type}` |
| Step output | an earlier step's [output](#step-outputs), with an optional `key` or `path`; read only | `{in: steps, id: langs, output: headers, key: etag}` |
| Path parameter | a value of the pipeline's [path template](#path-templates), by name; read only | `{in: path, name: id}` |
| Input | in a called pipeline, an [input](plugin-call.md#inputs-and-the-result) its Call step passed, or in a wrapper after its Continue, an [inner parameter](#inner-parameters); with an optional `path`; read only, missing when not passed | `{in: input, name: item_number}` |
| Outer pipeline parameter | an [inner parameter](#inner-parameters) of the wrappers around this pipeline, by name; write only, a target | `{in: outer, name: health}` |
| Context | a [context](#context) value, by name, with an optional `path` when read; read where a pipeline around this one (or this one) wrote it, written once by the pipeline that declares it, from Before | `{in: context, name: request_id}` |
| URL | the request's URL as it stands at the step, an earlier rewrite included, or one part of it by name: `scheme`, `host`, `port`, `path` or `query` (the query string); read by any step, written only by a Transform or Request step on the request ([From and To](#from-and-to)); named through the API, an import or the assistant | `{in: url, name: host}` |
| Method | the request's method; read only, named the same way | `{in: method}` |
| Upstream URL | where the request is sent: a reverse site's upstream, the URL itself through the forward proxy; read only, named the same way | `{in: upstream, name: url}` |

A header or query parameter sent more than once reads as its values
joined with `, `. All the query parameters, or all of a message's
headers, read as one JSON object of name to value (header names in
lower case), for a source only: a target names one. A written header
keeps its spelling when the message has it and takes the name you typed
when it does not; a header or query parameter written with a value that
is not a string gets it as JSON text. `Content-Length` and `Transfer-Encoding` are the proxy's and
cannot be written. A Script's target is always a whole body, never a
path in it: a script that changes one field decodes and encodes the body
itself. A Transform's body path is written into a JSON body (an empty one
starts as an object), with missing objects along the path created, as
**JSON set** does. A Request step's body written to a whole body brings
the call's `Content-Type` with it, replacing the message's own (see
[Request](plugin-request.md#where-the-response-goes)).

The step's side bounds what it may name. A step in Before reads and
writes the request and the variables: there is no response yet. A step
in After reads everything, the request as it was forwarded included,
and writes the response and the variables: the request has already
gone. A step among the Implementation's
[own steps](#an-implementation-of-its-own) reads and writes the request,
the variables and the response it is making. A step that names anything
else is refused on save ("a request step cannot read the response body: there is no
response yet"). A step in **On error** may name what the side of the
error allows. A request body step cannot write a query parameter, since
the request line is set before the body is read, and a response body
step cannot write the response status, set before the body is read. A
written status that would turn a response with a body into one without
(1xx, 204, 304), or the reverse, is not applied: the upstream's status is
kept and a warning logged.

A **variable** carries a value from one step to a later one of the
same pipeline, for one exchange: set on the request, it is read on the
response. Each pipeline has its own variables, so another pipeline on
the same exchange may use the same name for a value of its own. A
called pipeline starts each call with none, and the caller's are as
they were when the call returns. To give a value to another pipeline,
use [context](#context) (from a wrapper to the pipelines inside it), an
[inner parameter](#inner-parameters) (from the pipelines inside back to
their wrapper) or a call's
[inputs and result](plugin-call.md#inputs-and-the-result). A save
refuses a step that reads a variable no step of its pipeline writes,
and says so at the row that reads it when that is a Set value or an input
of a Call or For each.

A variable holds any JSON value, as large as the tenant's **Body
inspection cap** ([tenant settings](tenant-settings.md)) but never less
than 64 KiB, so it can hold a body. A pipeline holds at most 64; a step
that would go over either limit fails. Its name is letters, digits and
`_`, starting with a letter or `_`, at most 64 characters. The
[Executions](#executions) tab records a value up to 64 KiB whole, and
of a larger one its first 64 KiB, marked "(cut, N bytes)"; the
exchange itself keeps the whole value. Nothing outlives the exchange. A
template reads one as `${var.order_id}`.

A **path** reads one value inside a variable, with the dot syntax of a
body path: keys separated by dots, a number indexing an array.
`${var.order.customer.id}`, `${var.order.items.0.sku}` and, for all the
headers a [Request](plugin-request.md) step wrote to `h`,
`${var.h.etag}` (header names there are lower case). A variable that
holds text is read as JSON first, so a header carrying JSON works too;
text that is not JSON has nothing inside it. A path that leads nowhere
reads as an unset variable does: nothing in a template, absent in a
condition. The same path goes on a **Variable** condition (**Path**) and
on a variable used as a From (`{in: vars, name: order, path: items}`).

A To takes a path too, and sets that one value inside the variable,
which is then stored back whole: two Transform steps writing to `ctx`
at `tenant` and at `region` build `{"tenant": …, "region": …}`, which
a Request step can then send as its body. A variable no step has set
starts as an empty object, and a missing key on the way becomes one; a
variable holding JSON as text is decoded first and keeps the decoded
value. A step fails when the path cannot be set: a number or text in
the way, an array index past the end, or a variable holding text that
is not JSON. The variable's size limit counts what it holds after the
write. In a [To list](plugin-request.md), no two rows write the same
variable unless they name different paths, neither inside the other
(`ctx.a` and `ctx.b`, not `ctx` and `ctx.a`), and a **Headers** row
writes a whole variable only: its masking covers the whole variable.

A variable is shown and recorded like a header of the same name: the
tenant's header [masking](recording.md#masking) and
[redaction](recording.md#redaction) apply
to its name. The [preview](#previewing-against-the-recorded-exchange)
and the [executions](#step-outcomes) list, under a step that wrote, the
variables as they stood after it.

### Step outputs

Every step leaves what it produced under its [id](#step-ids), for the
steps after it in the same pipeline to read, without a variable:

| Step | Outputs |
|------|---------|
| Request | `body` (JSON when it is, else the text), `status`, `headers` (names in lower case) |
| Script | `body`, what it returned, and `outputs`, the values it set in its `outputs` table (kept when it returns `nil` too) |
| Transform | `body`, the result |
| Validate JSON | `valid` and `errors` |
| Call pipeline | `body`, the called pipeline's result |
| For each | `body`, what each run returned, in order, and `errors` |
| Store | `value`, `found` and the others its [page](plugin-store.md) lists |
| Continue, Upstream | `status` and `headers` of the response that came back |

A later step reads one as a source, **Step output** in the picker
(`{in: steps, id: get-order, output: body, path: id}`; `key` names a
header or a named output, and for a Script's **Named value** the name
field suggests the names the script
[declares](plugin-script.md#declaring-named-values), or without a
declaration the ones it sets with `outputs.<name> =`); in a template as `${steps.<id>.<output>}`
or `${steps.<id>.<output>.<key or path>}`
(`${steps.lookup.body.items.0.sku}`; a value that is not text is
written as JSON, a missing one as nothing, and each value in a
Request's URL is percent-encoded); in a **Step Output** condition of a
choice or a catch; and in a script as
[`steps`](plugin-script.md#what-a-script-reads). A
[Request](plugin-request.md) step with an empty To list only keeps its
outputs, and so does a [Script](plugin-script.md#what-a-script-writes)
with `targets: []`: the steps after it read what it returned as
`steps.<id>.body` and what it set as `steps.<id>.outputs.<name>`.

Renaming a named value a Script [declares](plugin-script.md#declaring-named-values)
takes what reads it along: a later step's **Step output** source, a
**Step Output** condition, a `${steps.<id>.outputs.<name>}` template and
a script's `steps.<id>.outputs.<name>` all name the new one, and so do
the Script's own `outputs.<name>` and its **Copy** rows, in the same
change, in the editor and on the canvas. The name is taken when you
leave its field, once it is valid and nothing reads the new name yet. A
script that keeps the whole `outputs` table of the step in a variable is
left as written. Changing the name in the script alone moves nothing:
the editor then offers to rename the declaration, which does.

A step reads only the steps before it: those earlier in Before, then
Implementation, then After, a step inside an earlier choice branch
included, and On error reads them all. A step in a branch that did not
run, or that failed, reads as absent. Saving a step that names a later
step, itself, or a step this pipeline does not have is refused, naming
both. Step outputs stay in their pipeline, and in the call they run in:
another pipeline, or a called one, never sees them. To keep a value for
a later step, write it to a variable; to give it to another pipeline,
use [context](#context) or an [inner parameter](#inner-parameters).

A step's `body` and `outputs` are kept only when a later step reads
them, so a large response body nobody reads costs nothing; `status`,
`headers`, `valid` and `errors` always are. Each output is held up to
the variable limit (the tenant's **Body inspection cap**, at least 64
KiB): a step whose output is larger fails with `step_output_too_large`.
The [executions](#step-outcomes) record a step's outputs under it as they
record its variables, cut at 64 KiB, with a `headers` output redacted
and masked by each header's name and a `body` output redacted by the
tenant's body patterns, as the exchange's own body is.

A step that reads a body step's output, and reads no body itself, runs
right after that step, in the body phase, when it writes only variables
or, in an Implementation's [own steps](#an-implementation-of-its-own),
the response (which is sent only when the request side ends): a Request
whose From is a script's output that read `req.body` sends its call
after the script, not on the head before it. Any other step that runs
on the head and reads a body step's output would run before that step
and read nothing, so saving it is refused: "reads the output of step
clean, which runs in the body phase, but this step runs on the head,
before it, and would read nothing: a step that reads a body step's
output may write only variables, or the response of an Implementation
of own steps". Write the value to a variable instead, or have the step
read the body itself.

A step that reads a variable written in the body phase, by a body step
or inside a [choice that waits](#choice-and-try), follows the same rule:
a Request that sends `${var.token}`, a Transform or Set from that
variable, or a Script that reads it runs after the step that wrote it,
on a request with no body too. A step that cannot follow, such as a Rewrite, still
runs on the head and reads the variable unset; the save warns about it.

### What a field suggests

A step's fields suggest in a list under the field (arrow keys and Enter,
or a click), in the Parallel layout and in the flow view's step details
alike. A field that takes a template (a Respond body or header value, a
Fail message, a Request URL, a Set value, a Rate limit or cache key, a
Store key, prefix, default or text value, a Return value)
lists the references it can read, as a
[Call input](plugin-call.md) does: the request's facts, the pipeline's
inputs, variables, path parameters and context names, the signed-in
client's fields (`${client.subject}`, `${client.groups}`; empty where no
one signed in, see [Reverse proxy](reverse-proxy.md)) and the outputs of
the steps before. A step inside On error or a Try's catch also lists
the [error's fields](#the-errors-details) (`${error.message}`,
`${error.status}`); elsewhere there is no error to read, so they are not
offered. A field for a header value, such as Respond's content type,
lists the header's typical values first; picking one replaces what the
field holds. In a JSON body the list opens as you type `${`.

A cache's Key lists only what a cache key can read, with the URL parts
(`${scheme}`, `${host}`, `${port}`, `${query}`) after `${path}` and the
request headers (`${header.accept-language}`) last, and first **Method
and full URL (the default)**, the key an empty Key already uses (typing
`url` finds it); picking it writes that key out so you can change it.

A list field suggests each entry where the cursor is: a catch's Errors
the proxy's [error types](#when-a-step-fails) (and `*` for any), a Request's
success statuses the status classes (`2xx` …) and the common statuses,
a response cache's Statuses the common statuses; a Fail step's type
offers the error types too. The Configuration step's Redact headers and
Redact query parameters take one name per line, and each line suggests
the source exchange's header or query names and the usual header names.
A Transform's or Map's new field name suggests the source body's paths,
since a field often keeps its name. A field whose value is free text, a
regular expression or a JSON document suggests nothing.

Name fields list the names already in use: a Store or cache's store
lists the tenant's stores, and a Throttle's or Circuit breaker's name
lists the names its kind uses in this pipeline and in the tenant's
other pipelines, each saying where. Two steps with one name share one
throttle or breaker, so picking a name joins it and a new name starts
its own.

### Tenant variables and secrets

A step can use the tenant's own
[variables](variables-and-auth-profiles.md), stored once on the tenant's
[**Variables**](app:/tenants/{tenant}?tenants_tab=variables) section, so a
service's address or credential lives there instead of in the pipeline.
A reference names the variable in double braces, and its kind says which
kind of variable it reads:

| Reference | Reads | Where it goes |
|-----------|-------|---------------|
| `{{NAME}}` | a plain variable | every setting that takes references, and conditions |
| `{{secret.NAME}}` | a secret variable | only what is sent toward the upstream |

A plain reference resolves when the step runs, never when the pipeline
is saved: the pipeline, its versions, its export and the compiled
pipelines module keep the reference text. A secret reference is checked
when the step runs and otherwise left as written: no step ever holds a
secret's value, which goes in as the proxy writes the request to the
upstream, after everything it records has been taken. A reference of
the wrong kind is refused on save ("{{TOKEN}} is a secret variable;
reference it as {{secret.TOKEN}}", and the other way round), so making
a variable secret stops every plain use of it. A name the tenant does
not define is saved with a warning, since an imported pipeline arrives
before its variables (the editor lists such names above its form); when
the step runs it fails with `unresolved_variable` ("variable {{NAME}}
is not defined") and nothing is sent in its place, as with a secret that
can no longer be decrypted. Pipelines read the tenant's variables in the
[environment](variables-and-auth-profiles.md#environments) their request
runs in, an environment's value over the global one; a schedule's or a
consumer's run reads the global ones. The save check looks at every
environment: a reference of the wrong kind in any of them is refused,
and a name Global does not define but some environment does is saved
with a warning naming those environments, since a request in no
environment or in another one fails to resolve it.

The settings that take references:

| Plugin | Settings | Plain | Secret |
|--------|----------|-------|--------|
| Rewrite | header values, query values (Add, Modify) | yes | on the request only |
| Transform | the values of Replace, Append, Prepend, Regex replace (its replacement), JSON set and JSON merge | yes | yes |
| Set | a **Text** value | yes | yes |
| Request | the URL's path and query, header values; its host and port a plain variable only | yes | yes |
| Respond | status, header values, body | yes | no |
| Fail | message | yes | no |
| Script | `tenant.var("NAME")`, `tenant.secret("NAME")` | yes | yes |
| Amazon SQS | the queue URL, region, access key id, receipt handle, FIFO ids and attribute values; the secret access key | yes, except the secret access key | the secret access key only |
| Conditions | match, branch and catch condition values | yes | no |

A secret never goes to the client. A setting whose result certainly
does (a response header, a Respond answer, a Fail message, a condition,
which could be used to test guesses) refuses a secret reference. A Set,
Transform or Script step may hold one on either side, so a
response-side step can build the body or variable a Request step then
sends; a step that writes the reference into the response, or copies
text holding it toward the client, sends the reference text, which is
all it ever had.

Two steps read a secret's value. An
[Amazon SQS](plugin-sqs.md#the-queue-and-its-credentials) step's secret
access key, exactly one `{{secret.NAME}}`, signs its calls and is never
sent, recorded or output. A [Camel](plugin-camel.md#variables-and-secrets)
step's written routes go to the Camel host with the values of the
variables and secrets they name, and the host resolves them there. A
route may use a secret only to connect, in the settings of an address
or of a connection it defines, never as a body or a header it sets.

**Where the value goes in.** Only the bytes the proxy writes to the
upstream carry the value: the request head and body it forwards for the
client, the call a Request step makes (resolved by the forward side as
it writes the call), and the request the preview's **Call upstream
now** sends. Everything else the proxy keeps or shows has the
reference, for every viewer, whatever the tenant's
[masking](recording.md#masking) and [redaction](recording.md#redaction)
say: the recorded exchange's headers, query, URLs and rewritten body,
the [executions](#executions), the
[preview](#previewing-against-the-recorded-exchange), the
[match tester](#the-match-tester), a played Request step's kept copy,
and the exchange a Request step's call makes. A rewrite of
`Authorization: Bearer {{secret.TOKEN}}` is recorded as exactly that,
and so is anything a later step copied it into.

**The step's author picks the server.** A secret goes to whatever host
the request goes to, so a malicious author can send it to a server of
their own and read it there. Pipeline authors are
[trusted with the tenant's secrets](members-and-clients.md#what-a-developer-does-not-see).

**Only a step's reference is resolved.** The value goes in only for a
reference a pipeline step of the same exchange wrote from its settings.
A `{{secret.NAME}}` that a client puts in its own request (a header, the
URL or the body) reaches the upstream as the text it wrote, so a client
of the proxy cannot have a tenant secret sent to a host it chose. To use
a secret, put the reference in a step's setting.

Three things follow. The proxy never looks for a value: text that
happens to equal a secret is recorded as it is, so nobody can learn a
secret by sending guesses and watching for a mask. A step cannot compute
with a secret: a script that base64-encodes `tenant.secret("TOKEN")` for
a Basic credential, or a regex that reshapes it, works on the reference
text, and the service refuses the result; put the reference where the
service reads it, as it stands. And a service that echoes a credential
back (an error page quoting the request, a redirect with the token in
it) is recorded as it answered, so keep its `Authorization` in the
tenant's masking or redaction lists too.

A secret reference that cannot be resolved as the request is sent (its
variable deleted since the step ran, or a value a header cannot carry)
fails the exchange with a 502, the call with `connection`, naming the
reference and no value. A Request step's body is searched for
references only up to the tenant's **Body inspection cap**: when the
body can hold one (its **From** reads a place a step may have written a
secret reference into) and is larger than the cap, the call is not sent
and the step fails `http_status` with 502. A larger body that can hold
none is sent as it is. Body steps of a pipeline on the call's host do
not change this, whatever they do with the body; a larger body limit on
that pipeline raises the cap.

A test or mock created from such an exchange copies the reference text
into its condition, where it is compared literally, and matches the
requests the pipeline goes on sending. Replaying the exchange through
the proxy runs the pipeline again: a step that sets the header or field
writes the reference afresh, and the value goes in. A reference that is
only in the recorded text the replay sends goes out as that text, as a
client's would; so does every reference in a replay direct to the
upstream.

## Conditions

Every pipeline has a **Host** and any number of match conditions; all
must hold. The host field offers **Any host** or **Specific hosts**. A
specific host pattern is compared case-insensitively against the
request host without its port or a trailing dot:

| Pattern                   | Matches                                    |
|---------------------------|--------------------------------------------|
| `api.example.com`         | Exactly that host, not the hosts below it  |
| `*.example.com`           | Every host below `example.com`, at any depth (`a.example.com`, `a.b.example.com`), never `example.com` itself |

A pattern is one of those two shapes, or **Any host**. The proxy refuses
on save a pattern it cannot read (`example..com`), a wildcard anywhere
but the front (`api-*.example.com`, `*.*.internal`), a regular
expression (anything starting with `^`) and a port (`api.example.com:8443`).
To match a port, add a **Port** condition; to match several hosts that
share no suffix, use one pipeline per host.

**Any host** runs the pipeline's conditions on every request to the
tenant. Both host shapes are looked up directly, never tried one
pipeline at a time, so name a host wherever you can.

Pipelines saved when the field took more were rewritten: a port became
a Port condition, and a regular expression naming one host
(`^api\.example\.com$`) became that host. One that could not be
rewritten (a wildcard pattern, a regular expression matching several
hosts) was disabled, with a notification naming it; give it a host the
field takes before you enable it again.

The [editor](app:/pipelines/new/flow) offers fifteen condition types under
**Add condition...**:

| Condition        | What it compares                                                     |
|------------------|----------------------------------------------------------------------|
| URL Pattern      | The whole URL, with **Equals (exact match)**, **Equals without query params**, **Starts with**, **Contains**, **Wildcard (use \*)** or **Regex**; a wildcard pattern starting with `^` is a regex |
| Path Pattern     | The path, with **Equals without query params**, **Equals with query params**, **Starts with**, **Contains**, **Wildcard (use \*)**, **Regex** or **Template (use {name})**. Equals without query params ignores a `?query` on the pattern; Equals with query params also asks that the request's query string is exactly the one after the pattern's `?`, parameters in the same order. Both equals and Starts with ignore leading slashes; Contains is a substring test; Regex matches anywhere in the path unless you anchor it. A [template](#path-templates) names parts of the path for the steps to read |
| Method           | One HTTP method (GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS)       |
| Protocol         | HTTP or HTTPS                                                        |
| Request Headers  | A request header by name, compared case-insensitively (a trailing `*` matches a name prefix), with **Equals**, **Exists**, **Contains**, **Starts with**, **Matches regex** or **Wildcard (use \*)** on its value |
| Query Parameters | A query parameter by name, compared exactly, with the same operators as Request Headers on its value |
| Port             | The request port                                                     |
| Client IP        | The client address with **Equals**, **Starts with**, **Contains**, **Regex**, **Wildcard (use \*)** (`10.0.*`) or **In List** (comma-separated, each entry an exact address) |
| Client       | The [client](members-and-clients.md#clients) the request authenticated as, picked from a list. A request that authenticated as none (reverse proxy traffic, a replay) never matches. The pipelines list names the user by id |
| Client Group     | A [group](members-and-clients.md#groups) of the client the request authenticated as, typed in the form groups take (`partners`). A request that authenticated as none never matches; negated, such a request always matches. A group taken from a user applies to its next request |
| Client Scope     | A scope of the token the request [signed in with](reverse-proxy.md#asking-clients-to-sign-in) at a reverse site, exactly, case included (`orders:write`). A request that signed in with an API key or a client certificate carries no scopes and never matches, nor does an anonymous one; negated, such a request always matches |
| Key Exchange     | How a connection's TLS key exchange stands: **Post-quantum**, **Classical (TLS 1.3)**, **TLS 1.2** or **Not TLS**, the words the [Monitor](monitor-tabs.md#key-exchange) and [Quantum readiness](quantum-readiness.md) use. Its **Connection** is **Client**, the client's connection to the proxy, known for every request, or **Upstream (response side)**, the proxy's connection to the upstream, made after the request side, which can be used only in a [branch or catch](#choice-and-try) on the response side (After, around the Upstream step, On error), never in the match or in Before. A connection the proxy could not tell (an upstream not dialed yet, a TLS 1.3 connection that reported no group) matches no value; negated, it always matches. See [Key exchange conditions](#key-exchange-conditions) |
| Request Body     | The request body with **Contains**, **Equals (exact match)** or **Regex** (see [Body conditions](#body-conditions)) |
| Request Body JSON | A JSON path into the body, e.g. `$.order.kind`, and an expected value; no value tests that the path exists |
| Request Body XML | An XPath into the body, e.g. `//kind`, and an expected value; no value tests that the path exists |

A regex that needs too much work on a value, in any condition, counts
as no match and is logged. A **Wildcard** ignores case.

A Request Headers or Query Parameters condition starts as **Exists**:
the header or parameter has to be there, whatever its value. The other
operators, `equals`, `starts_with`, `contains`, `regex` (or `matches`)
and `wildcard`, compare the value, case-sensitively but for `wildcard`.
A condition with an empty value, or with the operator `exists`, asks
only that the header or parameter is there, even when a value is filled
in. A Request Headers condition reads the request, in every section; in
a [branch](#choice-and-try) a **Response Header** condition reads the
response. Their name fields suggest the common request or response
headers and their value fields the typical values of the named header,
as a Rewrite step's header rows do.

The JSON:API, the MCP tools and an import accept `negate: true` on any
condition, which inverts it; the pipelines list prefixes such a
condition with **NOT**. In the editor, only a Key Exchange row
offers it, as **is** / **is not**. They also accept condition types and operators
the editor does not offer:

- `boolean` on `ssl`, `has_request_body` or `has_query_params`.
- A list of methods.
- `matches` on a `url` or `path` condition: a wildcard, or a regex when
  the pattern starts with `^`.

An operator its condition type does not take, such as `ends_with` on a
path, is refused when you save, with a message naming the ones it does
take; Method, Protocol, Port, Client, Client Group, Client Scope,
Key Exchange and `boolean` take `equals` only. `=` is the same as `equals`. A condition without an operator uses
its type's default. Conditions saved before this check are not refused
until you change them.

These conditions mean the same on a pipeline as on a
[mock or spy](tests.md#the-test-editor), apart from Client Group, Client
Scope and Key Exchange, which the test editor does not offer: a mock or
spy is matched without the client's groups. A condition of a type the proxy
does not know, or one missing the value it compares against (a method,
protocol or port without a value), never matches, so its pipeline never
applies. Older condition types are read as their current equivalent: `scheme` as **Protocol** (the scheme of the
listener the request arrived on), `header_exists` and `header_equals` as a
**Request Headers** condition, `query_param_exists` as a **Query Parameters**
condition, and `user_agent` and `content_type` as a condition on the
`User-Agent` and `Content-Type` headers. A `request_size` condition has no
equivalent and never matches; the proxy logs a warning naming the type.

`has_request_body` is answered from the request's head, since a pipeline
runs before the body has arrived: a request has a body when it declares
one, with a `Content-Length` above zero or a chunked transfer coding on
HTTP/1.1, and on HTTP/2 when its HEADERS frame does not end the stream and
does not say `content-length: 0`. A chunked body, or an HTTP/2 one without
a declared length, counts even if it turns out to be empty, on a mock or
spy too.

Conditions see the request as earlier pipelines left it, so a pipeline
with a Continue can feed one inside it.

### Private pipelines

Turn on **Private** under the host and the pipeline matches no request,
whatever its host and conditions: it runs only when another pipeline
calls it, with a [Call step](plugin-call.md) or a script's
`pipeline.call`. It keeps its host, so grouping by host puts it beside
its callers, and the host still says which site it belongs to (whether
an **Upstream** step can reach one). It never wraps another pipeline
and is never wrapped. Use it for steps several pipelines share, such as
fetching a token or looking up a record.

To try one, use **Send through** beside its **Private** tag. It carries the
name of the pipeline that takes the requests and calls this one, directly
or through others; with several of them it is a menu. It opens that
pipeline's **Send request** with **Live pipeline** picked under **Run**, so
the request is sent for real through what is live. The warning there says
when this pipeline has changes that do not run: ones you have not saved, or
ones saved but not released, which **Last saved version** runs. There is no
button when no such pipeline is found, as when a script puts the called
name together while it runs, on an earlier version, or for a viewer who may not
send requests.

Switching **Private** on also sets the pipeline's `path` label to
`[private]`, so organizing by path gathers the private pipelines. It is
set once, at the switch: change or remove the label like any other, and
switching **Private** off leaves it as it is. Add a `host` label naming
the host of the pipelines that call it, so that it sorts under that host
in the tree even with **Any host**. Saving through a tool or the
assistant sets neither label by itself.

A private pipeline gets no save warnings about requests failing with
`no_response` or about nothing calling it: no request reaches it, and
it may well be saved before its callers. The pipeline list and tree
mark it **private**, and the Call step's pipeline list shows private
pipelines first. The editor's preview and the flow view's dry run run
it as a call (**Run as a call** stays on), with the parameters a caller
would pass.

The flow view draws it as a call: a dashed frame round the diagram, a
**Private** tag at the right end of the bar above it saying how many
pipelines call it (its tooltip says how it runs), **Called
by** in the [Summary](#the-summary) with a link to each caller's flow, **Call
in** and **Return** in place of **Request** and **Response**, and a
**Parameters** box (each parameter's type, whether it is required and,
on a preview, the value passed) in place of the **Match** box. Its
panel is headed **Parameters**: each parameter with its type, default,
description and the value the preview's call passes, marked *edited*
(typed in the preview's inputs), *recorded* or *default*, editable as on
the Pipeline panel while you edit, and under them the match and the
**Private** switch. The card leaves
out the priority, which only orders matching. **Preview against**
offers **Last call** in place of **Last match**: the newest call into
it in the day, among its callers' last 50 runs.

Every run of a called pipeline, private or not, is recorded as an
execution of its own beside its caller's, on the same exchange: its
**Executions** list, its health and its figures in Search count the runs
its callers' steps made. A Call step gives one execution; a **For each**
or a Script that called the same pipeline several times gives one
together, holding the first call that failed (else the first), and its
record says how many calls the step made. The exchange's own views (its
pipeline executions, its changes, the cost of its pipelines) leave these
out: what a called pipeline did shows under the step that called it.

A private pipeline's tests are [call tests](pipeline-tests.md#call-tests):
each passes it parameters and context as a caller would and checks what
the call returned. **Save as test** on its **Tests** tab makes one from
the call the preview runs, and **New test** writes one with a row for
each parameter.

Pipelines that stood in for private ones before the switch existed, with
a host ending in `.callee.invalid` or the host `[private]`, were made
private with **Any host**; give each the host to group it under.

### Who may run a pipeline

Conditions decide which pipeline a request gets; they cannot keep a
client out. A request that misses a pipeline's **Client Group** or
**Client Scope** condition goes on to the next pipeline that matches, so a catch-all lower down
would answer it. A pipeline's **Access** settings refuse instead:

- **Groups**: clients in one of these groups may run the pipeline: a
  [client](members-and-clients.md) in the group, or a token
  token mapped to no client whose token lists it.
- **Clients**: these clients may run it, whatever their groups.
- **Scopes**: a client must carry every one of these scopes, from the
  token it signed in with, as well as pass Groups and Clients when
  they are set. A client signed in with an API key, a certificate or a
  password carries no scopes.

**Groups** and **Clients** show what is chosen as chips: untick a chip
to remove it. The search box under each finds the rest, a group by name
and a client by name or username; a short list is shown whole. Typing a
group no client is in and pressing Enter adds it. Such a group is marked
and named in a warning, since nobody but a token that lists the group
itself gets in through it, and so is an inactive client, which cannot
sign in, and a stored id of a client you cannot see.

Above them, **Who can run it** puts every block a request meets in
words: the blocks of the pipelines that may wrap this one with a
**Continue** (one that takes every request this pipeline takes, or only
some of them), then its own. A request must pass each block of every
pipeline it enters, wrappers included. It also counts how many of the
tenant's active clients pass the groups and clients, and warns when
none does. Scopes are not counted, as a client carries them only in its
token. A client's own view is **What it can call** on the
[Clients](members-and-clients.md#which-pipelines-a-client-can-run) tab.

A pipeline under an [API definition that checks
access](api-definitions.md#who-may-call-each-operation) does not need
these settings: the definition decides who may call each of its
operations before any pipeline runs, and the section says **Covered by
the API** instead. For the requests the definition lets through because
the client holds a scope, the settings of the pipeline and of its
wrappers are not checked; a request it lets through without one (an open
operation) still meets them.

With all three empty, the default, anyone may. Otherwise a request that
picks the pipeline and whose client the settings do not allow is
answered `403 Forbidden` with the [error answer](#the-error-answer) of
type `forbidden`. None of the pipeline's steps runs, its **On error**
does not see the refusal, and no other pipeline runs instead. An
anonymous client is refused too. Clients sign in at a reverse site with
an API key, a token or a client certificate
([Asking clients to sign in](reverse-proxy.md#asking-clients-to-sign-in)),
and through the forward proxy as a client. The pipeline's execution
records the error.

A pipeline that another pipeline calls with a [Call step](plugin-call.md)
is not checked: the pipeline that calls it was. In the
Text layout, an export and over MCP they are `access_groups`,
`access_clients` and `access_scopes`. The Text layout and an
export name the clients too, in `access_client_names`, and a
step that acts as a client carries its name in `as_client_name`
beside `as_client_id`. A save keeps only the ids, so editing a name in
the text changes nothing. An import into another environment lets in
that environment's client of the same name
([Import and export](import-export.md#importing)).

With [release control](#releases) on, a saved change to these settings
is not in force until a release that holds it is activated. Until then
the **Access** settings say **Saved, not live yet** and name the
revision the active release runs and whom it lets in, or that no active
release holds the pipeline yet.

### Path templates

A Path Pattern condition with the **Template** operator matches a path
made of literal segments and named parameters, and hands the parameters
to the pipeline's steps:

```yaml
- type: path
  operator: template
  pattern: /orders/{id}/lines/{line}
```

| Template | Path | Match | Values |
|----------|------|-------|--------|
| `/orders/{id}` | `/orders/AB-12` | yes | `id` is `AB-12` |
| `/orders/{id}` | `/orders/AB-12/` | yes | `id` is `AB-12` |
| `/orders/{id}` | `/orders/` | no | |
| `/orders/{id}` | `/orders/a/b` | no | |
| `/a/{id}/b/{n}` | `/a/x%2Fy/b/3` | yes | `id` is `x/y`, `n` is `3` |
| `/Orders/{id}` | `/orders/1` | no | |

A parameter is a whole segment, `{name}`, its name a letter or `_`
followed by letters, digits or `_`. It matches exactly one segment that
is not empty; there is no parameter for the rest of the path. Literal
segments are compared case-sensitively, and one trailing slash is
ignored. A value is the segment percent-decoded: `%2F` reads as `/`,
`%20` as a space, a `+` stays a `+`. A segment that decodes to a control
character, such as `%0D%0A` or `%00`, or to bytes that are not UTF-8,
such as `%FF`, does not match, so no value carries a line break into a
header or a URL. The query is not part of the path.

The steps read a value three ways:

- `${path.id}` in a template (a Respond body, a header, a Request URL):
  `${path}` alone stays the whole request path;
- the source **Path parameter** (`{in: path, name: id}`), read only;
- `req.path_params.id` in a [script](plugin-script.md#what-a-script-reads).

A value written into a [Request URL](plugin-request.md) is encoded
again, `/` included, since it was one segment: `x/y` goes out as `x%2Fy`.
A [Rewrite](#the-rewrite-and-transform-plugins) of the path writes it as
it is, without encoding.

A save is refused for a template the proxy cannot read (`/a/{}`,
`/a/{1x}`, a name used twice, `/a//b`, `/a/x{id}`, an unclosed `{id`),
for a second template condition in the same pipeline, and for a step
that reads a parameter the template does not name. The values belong to
the pipeline whose template matched: a pipeline inside it reads its own,
and a pipeline it [calls](plugin-call.md) reads none; the
caller passes a value on as an [input](plugin-call.md#inputs-and-the-result).

### Answering 405 when the path takes another method

A step can ask which methods the request's path would have been answered
with: `${allowed_methods}` in a template (`GET, POST`, empty when
none) and `req.allowed_methods` in a script (a list, empty when none).
They list the methods of the pipelines that answer the request
themselves (an Implementation of **Upstream** or of their own steps)
and whose host and conditions all hold for the request except their
**Method** condition. One last-resort pipeline with no conditions can
then answer like an API framework does, with no list of the API's paths
of its own:
`DELETE /v1/ping`, where only a `GET /v1/ping` pipeline exists, gets
`405 Method Not Allowed` with `Allow: GET`, and `GET /v1/nope` gets
`404 Not Found`.

Which pipelines count:

- Enabled pipelines only, in the set the request runs against: an active
  compiled version answers for its own pipelines, as the
  [match tester](#the-match-tester) does.
- A pipeline counts when it has a **Method** condition and its host and
  every other condition hold. A list of methods counts all of them; two
  Method conditions count only the methods both name.
- A pipeline whose Implementation is **Continue** never counts: matching
  it means the request goes on, not that the path is answered. A
  `GET`-only wrapper on paths ending in `/health` therefore does not make
  `DELETE /other-api/v1/health` a 405. Nor is a Continue listed that does
  reach the upstream: a `GET` Continue on `/legacy/*` and a "not GET"
  pipeline on `/legacy/*` that answers 405 give the latter an empty
  list, so write its `Allow` out.
- A pipeline without a Method condition matches every method, so it
  never makes a 405. Neither does a negated Method condition ("not
  DELETE"), which no `Allow` header can express, nor a pipeline with a
  [body condition](#body-conditions), since the body is not known when
  the list is read.
- The methods are written in capitals, each once, in pipeline priority
  order. `HEAD` is not added for `GET`; give the pipeline both if it
  answers both.

The list is read from the request as the step sees it, after earlier
pipelines' Before steps, like `${path}`, and only when a step reads it,
so a request an endpoint pipeline answers pays nothing for it.

The last-resort pipeline's Implementation, with a priority after every
endpoint pipeline (900):

```yaml
- plugin: script
  configuration:
    language: lua
    source: |-
      if #req.allowed_methods > 0 then
        return table.concat(req.allowed_methods, ", ")
      end
    target:
      in: vars
      name: allow
- type: choice
  branches:
    - when:
        - type: var
          name: allow
          operator: exists
      steps:
        - plugin: respond
          configuration:
            status: 405
            headers:
              - name: Allow
                value: ${var.allow}
            body: method not allowed
  otherwise:
    - plugin: respond
      configuration:
        status: 404
        body: not found
```

The script keeps the list in the variable `allow` only when it is not
empty, and the choice answers 405 with it or 404.

The last-resort pipeline matches every request, so a Continue in front
of it always reaches it, never the upstream. Each endpoint pipeline
therefore needs an **Upstream** Implementation or its own steps; with a
Continue, the last-resort pipeline answers its requests too, and its
methods are not listed. A pipeline made from an exchange of a reverse
site with an upstream starts with a Continue, so change it there. The
[match tester](#the-match-tester) shows the list under **Allowed
Methods**.

### Key exchange conditions

A **Key Exchange** condition lets a pipeline act on how a connection's
key exchange stands, in rules you already write, where the tenant's
[key exchange policy](certificates.md#post-quantum-key-exchange) can
only allow or refuse a connection. For example:

- a pipeline whose match has **Key Exchange** · **Client** · **is** ·
  **Classical (TLS 1.3)** can add a header or answer with a notice to the
  clients that could use a post-quantum key exchange but did not; with
  **is not** · **Post-quantum** it reaches every client that is not
  post-quantum, TLS 1.2 and plain HTTP included;
- a branch in After on **Upstream (response side)** · **TLS 1.2** can set a
  response header or a variable on the exchanges that still reach an
  upstream over TLS 1.2, so a search in the Monitor finds them.

The proxy reads the client connection's key exchange once, when the
connection is made, and the upstream's when it dials, so the condition
costs nothing per request. A [preview](#previewing-against-the-recorded-exchange) of a
recorded exchange reads both from the connections the exchange was
recorded on.

The match and Before are decided before the upstream connection is made,
so an **Upstream** condition is refused there when you save,
saying so.

An exchange the proxy answers without reaching an upstream has no
upstream key exchange: a hit of a [response cache](caching-and-store.md#the-response-cache), a
Return, and On error after a dial that failed. An **Upstream** condition
matches none of these, so one with **is not** matches them all; to flag weak
upstreams, compare with **Classical (TLS 1.3)**, **TLS 1.2** or **Not
TLS** rather than negating **Post-quantum**.

To write a key exchange out rather than branch on it, use
`${key_exchange}` (the client's connection) or `${upstream_key_exchange}`
(the upstream's) in a [Rewrite](#the-rewrite-and-transform-plugins)
value, a [Respond](plugin-respond.md) body or another template: each
reads `post_quantum`, `classical`, `tls12` or `none`, and nothing while
the proxy cannot tell, as for the upstream before it is reached. A
header set to `${upstream_key_exchange}` in After lets a search in the
Monitor find the exchanges whose upstream is not post-quantum.

A call a pipeline makes through the forward side (a
[Request step](plugin-request.md)'s, say) takes the **Client** key exchange of
the exchange that made it, since its own connection to the proxy never
leaves the machine; a call with no such exchange, such as one a message
source or a schedule makes, has none.

### Body conditions

The three body conditions work as they do on a
[mock or spy](tests.md#body-conditions), and like those they hold only
while the tenant's **Allow body matching** is on in the tenant's
[**Settings**](app:/tenants/{tenant}?tenants_tab=settings); while
it is off a pipeline with one never applies, and the editor says so under
the conditions.

A pipeline runs before the request body has arrived, so the proxy first
applies the pipelines to the request head. Only when a pipeline whose
other conditions hold has a body condition does it read the request body
into memory, up to the tenant's **Body matching cap**, and apply the
pipelines again with it; mocks and spies are then matched on the same
body. That request reaches the upstream only after the client has sent
all of it; every other request streams. A body over the cap, on HTTP/2
one without a `Content-Length`, or one in a content coding the proxy
cannot decode is not read, and the body conditions do not hold for it.

A negated body condition (`negate: true` through the API) holds when the
body does not match. A pipeline whose only conditions are body conditions
is refused unless its host pattern names one host: **Any host** or a
`*.example.com` suffix could match every request and have every body
read.

## The Rewrite and Transform plugins

A **Rewrite** step changes the head of a message, a **Transform** step
its body; to copy a value or set a fixed one, use a
[Set](plugin-set.md) step. Each works on the side its
[section](#the-sections) gives it: in Before on the request before it
is forwarded, in After on the response before it is returned. A
Rewrite step holds a list of `rewrites`, each naming its `type`; a
Transform step a list of `actions`, which carry no type. The editor
lists them under **Configuration**, with an **Add rewrite...** or
**Add action...** picker and a bin per row. A pipeline may hold any
number of either, in any order with its other steps.

```yaml
before:
  - plugin: transform
    configuration:
      actions:
        - action: json_remove
          field: password
implementation:
  - type: continue
after:
  - plugin: rewrite
    configuration:
      rewrites:
        - type: headers
          remove:
            - Server
```

A step stores no `direction`; one that names one is refused ("settings
take no direction: the side is the step's phase"). An entry the step
does not take is refused on save, naming the section, the step and the
entry's position: "before step transform-1: request action 1: a
Transform action has no "type"; drop "type": "body"". A Transform
step's actions work on either side. On the response a Rewrite changes
headers only: moving a Rewrite step into After keeps its rows, but a
path, query, host, URL or protocol rewrite there is refused on save
("after step rewrite-2: response rewrite 1: a Rewrite step on the
response changes headers only, not "rewrite"") until those rows are
removed or the step is moved back.

**Request Rewrite transformations** change the request head before it is
forwarded:

| Transformation      | Fields                                                      |
|---------------------|-------------------------------------------------------------|
| Protocol Rewrite    | Target protocol HTTP or HTTPS                               |
| Host Rewrite        | **Target host**, e.g. `localhost:8089`; one per step        |
| URL Rewrite         | **Target URL**, e.g. `https://staging.example.com/api/v2`; one per step |
| Header Manipulation | **Add**, **Set** and **Modify** (a name and a value per row), **Remove** (a name per row) |
| Path Rewrite        | **New path** — the path is replaced by this literal value    |
| Query Parameters    | Add, modify and remove query parameters, like headers        |

What each one does exactly:

- **Protocol Rewrite** sets the scheme. The port is swapped only between
  the defaults, 80 for HTTP and 443 for HTTPS; any other port stays. On a
  [reverse site](reverse-proxy.md) only the scheme changes: the request's
  port is the one the client came in on, and the request goes to the
  site's upstream host and port with the new scheme.
- **Host Rewrite** replaces the host and port and the value of the
  `Host` header, keeping the header name's casing. The scheme is kept,
  except that a target of `localhost`, a `*.internal` or a `*.local`
  name on port 443, or on a port above 8000 ending in 443 such as 8443,
  is dialled over HTTPS. One per step ("Only one host rewrite is allowed
  per step").
- **URL Rewrite** sends the request to another URL: its scheme, host,
  port, path and query replace the request's, and the `Host` header takes
  the new host (with the port unless it is the scheme's default). The
  target has to be an absolute `http` or `https` URL with a host and no
  space or control character, or the pipeline is refused. One per step
  ("Only one URL rewrite is allowed per step").
- **Header Manipulation** runs Add, then Set, then Remove, then Modify.
  Add and Set both give the header your value whether or not the message
  carried it (an API key): a header of the same name in any casing is
  replaced and keeps the spelling the message had, a new one takes the
  name as you typed it. Modify only changes a header that is already
  there, found case-insensitively. Remove is case-insensitive. Add, Set
  and Modify values are
  templates: `${client_ip}`, `${request_id}`, `${timestamp}` (Unix
  seconds), `${method}`, `${path}`, `${key_exchange}` and
  `${upstream_key_exchange}` (a
  [connection's key exchange](#key-exchange-conditions)),
  `${client_cert.<field>}` (the verified
  [client certificate](reverse-proxy.md#client-certificates) of a reverse
  site that asks for one), `${client.<field>}` (the
  [signed-in client](reverse-proxy.md#asking-clients-to-sign-in):
  `id`, `name`, `method`, `subject`, `issuer`, `groups`, `scopes`),
  `${path.<name>}` (a
  [path template](#path-templates) value),
  [`${allowed_methods}`](#answering-405-when-the-path-takes-another-method),
  `${var.<name>}` and `${var.<name>.<path>}`
  (a [variable](#sources-targets-and-variables), JSON as JSON text,
  nothing when unset), `${steps.…}`, `${input.…}`, `${context.…}`,
  `${error.…}` in a catch or On error, and the tenant's
  [variables](#tenant-variables-and-secrets) as `{{NAME}}` and
  `{{secret.NAME}}`. A `${…}` that is none of these is refused when the
  step is saved, naming the one it most likely meant
  (`${vars.x}`: "did you mean `${var.x}`?"); this holds for the templates
  of every step but a body, which may carry JavaScript's own `${…}`, and
  a step saved before keeps running with the text as it is. A header name must be a valid one (letters, digits
  and ``!#$%&'*+-.^_`|~``, no spaces and no colon), or the pipeline is
  refused with "is not a valid header name". A change to
  `Content-Length` or `Transfer-Encoding`, in any casing and on either
  side, is left out: the proxy frames the body it sends. The step's
  execution lists it as skipped.
- **Path Rewrite** replaces the whole path with the literal you type,
  adding the leading `/` if it is missing, and keeps the query string.
  There are no capture groups or placeholders. It may not contain a
  space or a control character (write `%20` for a space): "carries a
  space or a control character".
- **Query Parameters** Add sets a parameter, Remove drops it, and Modify
  sets it whether or not it exists, unlike Modify for headers. Query
  values are templates as header values are.

Header and query manipulations are edited as rows: **Add** under a list
(add, set, modify or remove; set for headers only) appends a row, the
bin removes it. A row without a name is not stored. A name keeps the
case you type; when a name repeats in **Add**, **Set** or **Modify** the
last row wins and the earlier one says so.

The fields take effect as you type (the preview follows a moment after
you stop). Fields suggest in a list under the field (arrow keys and
Enter, or a click). A header name field suggests the common headers of
its side, each with a line saying what it is, and, for a pipeline made
from an exchange, the headers recorded on that side first, marked **In
the source exchange**. A header's value field suggests the typical
values of the header its row names: `application/json`,
`application/x-www-form-urlencoded` or `multipart/form-data` for
`Content-Type`, `Bearer ` for `Authorization`, `no-cache` or
`max-age=3600` for `Cache-Control`. For a pipeline made from an
exchange, a query parameter name field suggests the request's
parameters, and a JSON action's field the paths of that side's
recorded body, such as `$.user.name`. Where a name matches a recorded
one, the value field shows the recorded value as a hint, redacted and
masked as the preview shows it to you. Through the
API, an MCP tool or an import a request Rewrite step can also carry a
`path` rewrite with action `prefix`, `strip_prefix` or `rewrite`. A
path rewrite that would send a `.` or `..` segment (`%2e`, `..%2F` and
`..;` included) fails the step with `write_refused`, so a prefix such as
`/customers/acme` keeps a client inside it.
[Plugins](reference-plugins.md) lists every field each kind of rewrite
and body action takes.

A WebSocket handshake is a request too: request Rewrite steps apply to
it before the upgrade, so a pipeline can add a header to it or send it
to another host. On a [reverse site](reverse-proxy.md) the WebSocket
always goes to the site's upstream. Response steps do not apply to a
WebSocket. For that reason an upstream's answer to a handshake that is
not an upgrade is not passed on whole when a pipeline matched the
request: a `2xx`, the upstream answering it as a plain request, becomes
a `502`, and any other status reaches the client without its body and
with only `WWW-Authenticate`, `Location`, `Retry-After`,
`Sec-WebSocket-Version` and `Date` of its headers.

**Response Rewrite transformations** offer Header Manipulation only,
applied to the header list as it arrives so duplicate headers such as
`Set-Cookie` survive.

### From and To

A new Transform step changes its section's body and has neither of
these; moving a value from one place to another is a
[Set](plugin-set.md) step's job. A step saved with them keeps them and
keeps working: it reads one value from its **From** and writes the
result of its actions to its **To**, two
[locations](#sources-targets-and-variables) its section allows. A From
and To left at the section's whole body are stored without them:

```yaml
- plugin: transform
  configuration:
    source:
      in: request_headers
      name: X-User-Id
    target:
      in: request_body
      path: user.id
```

Without actions the value is copied. With actions they run on the value
read: a string as it is, any other JSON value as JSON text, read back
as JSON when it still is. A source with nothing there skips the step,
saying which. A step that names its section's body runs on the body,
which the proxy then holds; any other runs on the head and holds none.
On the request the To may also be a part of the URL (`in: url`, with
`name` `path`, `query`, `host`, `port` or `scheme`, or none for the
whole URL), unless the From is the request body: the request line is
set before the body is read. The `Host` header follows a new host or
port. A response step whose source is the request body has the request
body kept until the response.

A value read from a header is still treated as that header where the
step puts it:

- A header written to a variable, a context name or an outer pipeline
  parameter is treated as that header wherever it is recorded or shown,
  and so is the step's **Result** output.
- When the To is a path inside a variable, the whole variable is treated
  as that header.
- All the headers are treated each as its own header, at any depth.

### Content type

A Transform step whose actions change the body's format (a **Replace**
that puts JSON in place of XML) names the new `Content-Type` in
**Content type** (`content_type`): one header value, checked as the
[Script's second return value](plugin-script.md) is, written where the
header stood or added when the message had none. The field suggests the
common media types (`application/json`, `application/xml`, …). Left
empty, the header stays as it was. It goes with a write of the step's own body; a step
pointed at a header, a query parameter or a variable ignores it. A new
Transform step's field starts with the content type the step would see
at its place on the exchange the
[preview](#previewing-against-the-recorded-exchange) runs on, as the
enabled steps before it leave it; it is empty without an exchange.

### Body transformations

A Transform step's **Add action...** lists the body actions below, on
either side; picking one adds that action with its fields empty. It is
stored as, for example, `{action: append, value: "!"}`. To change an
action's kind, remove it and add another. **JSON set** is no longer
offered (a [Set](plugin-set.md) step with a body path does it), but a
stored one keeps working and editing.

| Action        | Fields | Effect |
|---------------|--------|--------|
| Replace       | Value  | The body becomes the value |
| Append, Prepend | Value | The value goes after, or before, the body |
| Regex replace | Pattern, replacement | Every match of the pattern is replaced |
| JSON set      | Field, value | Sets the field of a JSON object body. The field is a dot path, `user.address.city`, where a number addresses an array element (`items.0.price`); missing (or null) objects along it are created, and a string, number or boolean in the way makes the action skip rather than be replaced. The value is JSON: `42` is a number, `"42"` a string, and text that is not JSON is set as a string |
| JSON remove   | Field  | Removes the field |
| JSON rename   | Field, new field | Renames the field, or moves it: the new field is a path written the same way (`user.name` to `user.full_name`). Within one object the key keeps its place among the others, and a key of the new name already there is replaced; to any other path the value is removed and set there as JSON set does. A field that is not in the body makes the action skip |
| JSON merge    | Value (a JSON object) | Merges the object into the body, nested objects key by key |

A value and a replacement take `${…}` references (`${var.user}`,
`${steps.lookup.body}`, `${path}`) and tenant variables, resolved as
the step runs. A reference that does not resolve fails the step.

Keys keep their order and only what the transformation names changes. A
JSON action writes only the values it changes, compact; the rest of the
body keeps its bytes as they came, its whitespace, number spellings
(`1.50`, `1e3`) and escaped characters included. The same holds for a
Set step that writes a field of a JSON body. A key that appears twice
in one object stays twice; JSON set changes the first one and JSON
remove removes both. A JSON action on a
body that is not a JSON object is skipped, and the other actions of the
step still run. A step with an action that could never work (a pattern
that does not compile, a JSON action without a field, a JSON rename
without a new field, a merge value that is not an object) is refused
when you save it.

#### Streaming the body

A Transform step on its own body whose actions are all **Replace**,
**Append** and **Prepend** works on the body as it passes, and so does a
[Script with `each`](plugin-script.md#a-script-per-record). When every
body step of a side does so, the proxy does not hold that body: the
upstream or the client gets it as it arrives, with the values added
before and after it (or in its place, for Replace), and with its length
left open (chunked on HTTP/1.1, no `content-length` on HTTP/2). The step's
outcome reads `streamed`, and the body limit, the inspection cap and the
spool threshold do not apply to a body that is not held.

The side's body is held as described below instead when any body step on
it holds (another action, a From or To, a value that names a
[secret](#tenant-variables-and-secrets), or another plugin), when the
body is compressed, when a spy checks the body, when a response step
reads the request body, when a pipeline's [body limit](#body-size) is a
number of bytes set to refuse (a limit of 0 never refuses, so it does not
hold the body), when the client speaks HTTP/1.0 (it cannot take a chunked
body), and, for a request, when the body was already read to match on or
the request goes on over HTTP/2 from an HTTP/1.1 client. The editor
marks which steps stream and why the others hold, and
`validate_pipeline` says it per side. A streamed request body is never
re-sent to the upstream.

Since the head goes out before the body, a streamed body that breaks off
partway (the client or the upstream stops sending, or a connection drops)
cannot get an error status any more. A response is cut off where it
stopped; a request's upstream gets a body that ends early, and the
client, unless it is the one that left, gets the proxy's error. A held
body is complete before anything is sent.

A streamed step that fails partway (a Script's `each` that raises, or a
body that stops being the JSON array or XML document it maps:
`malformed_body`) ends the body the same way: the response is cut off,
and a request's client gets `400` when its own body was malformed,
`502` otherwise (over HTTP/2 the stream is reset). On error does not
run and **on failure: go on** does not apply, since part of the body has
already gone. The execution records the failure as for a held body,
and the exchange's [termination](recording.md#terminated-exchanges)
blames the pipeline (`pipeline_failed`), or the side that sent a
malformed body.

Body steps of every plugin (a Transform body action, a Script that
reads or writes a body, a Validate JSON) run only while the tenant's **Allow
body transformations** is on (the default for a new tenant) in the
tenant's [**Settings**](app:/tenants/{tenant}?tenants_tab=settings); while
it is off they fail or are skipped as below, and a step that failed
because of it links there from the preview and the executions. A held
body is expensive: it is kept up to the tenant's **Body inspection
cap** (in memory, or on disk past the [spool threshold](#body-size)),
decoded, rewritten, compressed again with its own coding and only then
sent on with a new `Content-Length`, so the upstream or the client gets
nothing until the whole body has arrived.

#### When the body cannot be held

A body step the pipeline reaches either runs or fails: it is never
skipped silently because the proxy could not hold the body, unless the
pipeline's [**Over the limit**](#body-size) is **Bypass**. While
**Allow body transformations** is off for the tenant, the editor says
under the pipeline's first body step which of the two the pipeline does,
with a link to the setting, and the [pipelines list](#the-pipelines-list)
marks the pipeline. The proxy cannot hold a body when:

- **Allow body transformations** is off for the tenant (steps that would
  stream the body do not run either);
- the body is over the tenant's **Body inspection cap**, or over the
  pipeline's own [body limit](#body-size);
- it is compressed in a coding the proxy cannot decode, or does not
  decode;
- it is an event stream (`text/event-stream`) or a `206` partial
  response;
- the proxy has no room left to hold bodies, in memory or on disk (its
  held-bytes and held-disk budgets), or could not write the body to
  disk.

With **Refuse** (the default), the first body step the walk reaches
fails: with `body_too_large` when the body is too big, and with
`body_unavailable` for every other reason. The error's message says why
("body transformations are off for this tenant"), so a
[catch](#choice-and-try) or [On error](#on-error) can answer, or tell a
size problem (raise a limit) from a configuration one. Nothing
answering, the client gets 413 for a request body too large, 503 with a
`Retry-After` for a request body the proxy had no room for, and 502
otherwise. A step in a branch the request does not take does not fail,
and a Respond or Fail after the body step still runs where the walk
reaches it. A step set to **on failure: go on** lets the walk go on and
the body through untouched. With **Bypass**, the body steps are skipped,
the execution records why, and the body goes on as it came; a
[Validate JSON step](plugin-validate.md) still fails, since it demands the
body.

On error runs on the same body, by the setting of the pipeline the On
error belongs to: with **Refuse** a body step in On error fails too and
its error goes on outward, while a Respond or Fail there still answers
or fails, so put the Respond before any body step. With **Bypass** the
On error body steps are skipped.

A step that makes the body larger than the cap fails `body_too_large`
too in a pipeline that refuses; in one that bypasses its change is
undone and the original body goes on. Either way the step has already
run when this is found: what it wrote to the exchange (the body, a
header, a variable) is dropped, but a call it made to another service
has happened.

A message without a body is not refused: a request without one, a HEAD
response, a 204 or a 304. Its body steps are skipped, a Respond or Fail
after them still runs, and on the request side a Validate JSON step fails, as
it always did.

For example, a health check whose wrapper pipeline sets the status in a
head step and swaps the body in a body step: with the tenant's body
transformations off, the body step fails `body_unavailable` and the
wrapper's On error answers, instead of the client getting the right
status with the wrong body. Set a pipeline to **Bypass** to have its
body steps skipped instead.

The pipeline's [execution](#executions) records whether its body
transformations were applied, left the body unchanged, failed, or were
skipped and why.

### Body size

A pipeline's **Body limit (bytes)** (`body_max_bytes`) raises the
tenant's Body inspection cap for the exchanges the pipeline matches: its
body steps take a request or response body up to that size. 0 means as
much as the proxy allows any held body, 1 GiB unless the operator set
another ceiling, and a limit above that ceiling means the ceiling too.
Left empty, the tenant's cap applies. When several matched pipelines set
a limit, the largest applies to the exchange, and 0 is larger than any
number; a limit below the tenant's cap changes nothing.

A pipeline whose body steps all only pass the body on as it is, such as
a [Request](plugin-request.md) step that sends it, never reads the body
into memory, so the proxy holds the body for it up to the ceiling
whatever the limits say. The limit worked out above then applies to
every other pipeline the exchange matches: a body over it is, for such
a pipeline, a body the proxy cannot hold, and its **Over the limit**
decides (below), so its first body step fails or its body steps are
skipped while the Request step still sends the body. A body a step
changes is bounded by the limit too, never by the ceiling. A Request
step whose **Source** picks part of the body with a JSON path reads the
body, without loading it, to find the part, and loads only that part,
within the limit worked out above: on a larger body
the step fails with `invalid_source`; when the proxy has no memory to
spare for the part it fails with `memory_limit` (503 with a
`Retry-After` for a request, 502 for a response), and with
`body_too_large` when the part could never fit.

A body the steps hold stays in memory up to the tenant's
[**Spool threshold (bytes)**](tenant-settings.md) (1 MiB unless changed;
a [Configuration](#the-configuration-plugin) step can set its own with
`spool_threshold_bytes`). Past it, the body is written to a file in the
body storage directory, in the tenant's folder for the day, while the
steps run, and the file is removed when the exchange is done. That
lets a limit go beyond what the proxy would want in memory: the steps
still read the whole body, each in a process of its own (below), and a
step that changes the body produces it in memory, but the held body
waits on disk. Those files take disk together: each holds up to the
pipeline's limit (with 0, up to the ceiling), so a large limit needs
room in the body storage directory, and the proxy bounds what they take
across all tenants (half the free space it found at start unless the
operator sets another limit). An HTTP/2 client or upstream gets a large
held body in pieces as it takes them in.

**Over the limit** (`over_limit`) says what the pipeline's body steps do
with a body the proxy cannot hold: one over its limit or the tenant's
cap, and every other case in
[When the body cannot be held](#when-the-body-cannot-be-held):

- **Refuse** (the default): the first body step fails
  (`body_too_large` or `body_unavailable`) and the body is not sent on.
  A body whose length is declared is refused before it is read; one
  without a declared length, when it crosses the limit. When a pipeline
  that only passes the body on holds it (above), the body is read first
  and refused at the first body step.
- **Bypass**: the body goes through untouched and the execution records
  why (`body over the limit`, `body over the cap`, `body transformations
  are off for this tenant`, …). Any limit may bypass; with 0, or a limit
  at or above the ceiling, the body is held up to the ceiling, and a body
  past it is refused whatever **Over the limit** says (below). Since the
  largest limit applies, a pipeline at 0 lifts the limit of every other
  pipeline the exchange matches.
- **Warn**: the body steps run on a body over the limit as on any other,
  and a body a step leaves past the limit goes on. The proxy holds every
  body whole for such a pipeline, up to the ceiling, so its steps never
  stream the body. Each step that ran on such a body says so in its
  execution (`over_limit`, with the body's size and the limit), the log
  gets a warning at most once a minute, and the tenant gets one
  notification per pipeline in **Alerts** with how many bodies went over
  and the largest. The notification stays until someone acknowledges it
  or the pipeline stops warning on that body: **Over the limit** set to
  **Refuse** or **Bypass**, or a **Body limit** of 0 or at least that
  largest body (an empty one counts as the tenant's limit). With
  releases on, that happens when a release with the change is
  activated, not when you save. The limit the notification names is the
  one in force for those bodies, which is the largest **Body limit** of
  the pipelines reading the body, or the tenant's limit. A body the proxy cannot hold for another reason (a
  budget, transformations off, a coding it cannot decode) is refused as
  under **Refuse**, and a body past the ceiling is refused all the same.

Which to pick: **Refuse** when a body the steps did not check must not
reach the upstream or the client, such as a body a step validates or
masks. **Bypass** when the steps only improve a body that is fine
without them, such as a header added to JSON or a field renamed for
convenience. **Warn** while you learn how large the bodies really are,
or when a body over the limit must still be worked on: the steps keep
running, but each such body is read whole, so a very large one can still
fail on memory (below), and the notification tells you which limit to
set.

A body past the ceiling is always refused: 413 for a request body, 502
for a response body, whatever **Over the limit** says. An
[On error](#on-error) still runs and may answer with an error status of
its own, but an answer of 2xx or 3xx, or none, gives the refusal's
status, since what was read of the body is gone.

The editor shows **Over the limit** whether or not the pipeline sets a
limit, since it also decides the other cases; the ⓘ beside it says so.

Two limits keep large bodies from taking the proxy's memory: one on each
step that works on a large body, and one on the bodies the proxy holds
across all tenants.

#### A step's own memory

A step that works on a body larger than 64 KiB, or on one written to
disk, runs in a process of its own, which reads the body there, with
sixteen machine words per byte of the body (for a response step that
reads the request body too, of both bodies), at least 128 MiB; past that
it is stopped and fails with `memory_limit`.

Such a step first reserves what it is expected to take against the bound
on memory below: a multiple of the size of the bodies it reads, by
plugin and by what the step does with them:

| The step | Times the size of the bodies it reads |
|----------|---------------------------------------|
| A **Script** that keeps the body text | 6 |
| A **Script** that runs per record (see the Script page) | 6 |
| A **Transform** that edits the text | 8 |
| A **Transform** with a JSON action among its actions | 16 |
| A **Script** that decodes the body as JSON or XML | 22 |
| A **Script** that runs the body through `upper`, `lower`, `reverse` or a `gsub` with a function | 52 |
| A plugin that names none | 10 |

The step's line in an execution shows:

- the most memory it reached and its limit, `peak 41 MB (limit 128 MB)`,
  so you can see how close a step runs to being stopped;
- what the proxy reserved for it, `reserved 6× 60 MB`;
- `waited 1.2 s` when it had to wait for that memory.

#### Waiting for memory

When the proxy has no room for a step's reservation, the step waits its
turn:

- It waits up to 10 seconds and at most half the step's own time. The
  operator can change the 10 seconds. A light step that runs on the
  connection itself, rather than on its own, waits a second at most, so
  it does not hold up the connection's other requests.
- Then it fails with `memory_limit`: 503 with a `Retry-After` as long as
  that wait (10 seconds unless the operator changed it) for a request,
  502 for a response.
- A step that finds 100 others waiting already fails the same way at
  once.
- A step that could never fit, its reservation larger than the whole
  bound, fails at once with `body_too_large`.
- Steps get their memory in the order they asked, except that a small
  one may go ahead of a large one during that one's first second of
  waiting, so one large body does not hold up all the small ones behind
  it.

A body on an HTTP/1.1 connection waits in the same line before it is
held, and leaves it when the client hangs up meanwhile; one on HTTP/2 is
not held when there is no room.

#### The bounds across all tenants

The proxy bounds the bodies it holds in memory for body steps across all
tenants (a quarter of the machine's memory unless the operator sets
another limit, and less while the proxy runs short of memory); a body
written to disk counts only up to the spool threshold. A body that would
pass the bound is not held:

- a pipeline set to Refuse fails its body step with `body_unavailable`;
- one set to Bypass lets the body through untouched;
- the execution records `held-bytes budget`.

The proxy is busy rather than the request wrong, so a request refused
this way gets 503 with a `Retry-After` as long as the wait for memory,
10 seconds unless the operator changed it (a response, 502).

The disk has the same kind of bound, and can fail:

| What happens | The body | The execution records |
|--------------|----------|-----------------------|
| The body would pass the bound on disk | Not held, the same way | `held-disk budget` |
| The body cannot be written to disk (a full disk, a folder the proxy may not write) | Not held either | `spool failed` |
| The disk fails after part of the body was already written | The exchange fails instead | |

In the last case the client gets 503 for a request body, with a
`Retry-After` when the bound on disk was reached, 502 for a response
body, or its HTTP/2 stream is reset.

A spy on an exchange whose pipeline raised the limit sees the whole
body the pipeline held, or its first spool-threshold bytes when the
body was written to disk.

A mock's body is rewritten like an upstream's: a matching mock answers
and its body goes through the response steps under the same conditions.

Mocks and spies are matched, and the exchange is recorded, on the body as
the client or the upstream (or the mock) sent it, not as the pipelines
left it. A spy's
response assertions are the exception: they run after the response
steps, on the body and the `Content-Length` the client receives. The
exchange keeps the body the pipelines produced as well: on the monitor's
[HTTP](app:/monitor?monitor_tab=http) tab an expanded exchange whose body
a pipeline rewrote has an **After pipelines** / **Before pipelines**
switch above that body, and the pipeline's execution shows the two side
by side. Both
are masked like any recorded body.

### Body index

A pipeline's **Request body index** and **Response body index**
(`request_body_index`, `response_body_index`: `auto`, `always`, `off`)
say when the body's JSON index is built. The index records where the
large values of a JSON body are, so that a step reading one field (a Set
of `payload.order.id`, a Request step's **Source**) finds it without
parsing the whole body; it is built once and every later step of the
exchange reads through it, until a step replaces the body.

- **Auto** (the default) builds it at the first step that reads a JSON
  path in a body of 64 KB or more, or in a body held in a file, and at
  the first step that writes one (a Set row into `payload.order.status`)
  whatever the body's size: a write edits the body through the index,
  which later steps then read.
- **Always** builds it before the first body step of that side, for a
  body whose content type says JSON, whether a step reads it or not.
- **Off** keeps none, so each path read scans the body again (a body
  under 64 KB is then parsed whole); a write still edits through an
  index, which is dropped after it.

When several matched pipelines set it, **Always** wins over **Off**, and
**Off** over **Auto**, whichever pipeline sets it. A body that is not
valid JSON fails a path read with "the body is not JSON".

Every execution records how each body was indexed, whatever the
setting: its details list **Body index**, for instance **Request Auto ·
indexed**, **Response Auto · no body steps**. **indexed** means the
index was built, **scanned, not JSON** that a scan found the body is not
JSON, **not indexed** that the body steps ran without building one,
**no body** that the message has none (a GET, a HEAD, a 204 or 304
answer), **body steps skipped** that the side has a body and body steps
but they did not run (a **Bypass**, a body the proxy could not hold), and
**no body steps** that the pipelines have none on that side.

## The Configuration plugin

A Configuration step does two things for the requests its pipeline
matches. Its **proxy settings** replace tenant settings, or add to them,
and replace a reverse site's **Add Server-Timing**; it hands them to the
forwarder and never changes the request. Its
[**plugin settings**](#plugin-settings) give other plugins' steps values
they leave empty.

### Proxy settings

| Field                     | Setting key           | Values |
|---------------------------|-----------------------|--------|
| **Retry Policy**          | `retry_policy`        | `disabled`, `safe`, `idempotent`, `all_methods` |
| **Timeout (milliseconds)** | `timeout_ms`         | 1000 to 600000 |
| **Protocol Preference**   | `protocol_preference` | `http1`, `http2` |
| **Spool threshold (bytes)** | `spool_threshold_bytes` | 65536 to 1073741824 |
| **Large bodies**          | `large_body_recording` | `file`, `truncate` |
| **Record exchange**       | `record_exchange`     | `true`, `false` |
| **Record execution**      | `record_execution`    | `true`, `false` |
| **Response decompression** | `response_decompression` | `true`, `false` |
| **Add Server-Timing**     | `send_server_timing`  | `true`, `false` |
| **Pipeline call traceparent** | `pipeline_calls_send_traceparent` | `true`, `false` |
| **Redact headers**        | `redact_headers`      | header names |
| **Redact query parameters** | `redact_query_params` | parameter names |
| **Redact request body**   | `redact_request_body` | regular expressions |
| **Redact response body**  | `redact_response_body` | regular expressions |
| **Error answer detail**   | `error_detail`        | `none`, `pipeline`, `full` |

**Use Tenant Default**, or an empty timeout, spool threshold or list,
leaves the tenant setting in force; **Use Site Default** leaves the
site's **Add Server-Timing** in force. In the editor a list takes one
entry per line; over the API and MCP it is an array of strings, or one
string for a single entry. The five on/off fields also read `on`/`off`
and `yes`/`no`, and a string of digits is read as a number.

- **Retry Policy** replaces the tenant's retry policy for a request the
  upstream received but did not answer (a timeout or a dropped connection
  on the response): **Disabled** never re-sends, **Safe** re-sends GET,
  HEAD, OPTIONS and TRACE, **Idempotent** adds PUT and DELETE, **All
  Methods** re-sends anything. A request whose body has already been sent
  upstream is never re-sent under any policy.
- **Timeout (milliseconds)** replaces the tenant's read timeout for that
  request: the wait for the upstream's response head, the gap allowed
  between response chunks, and the idle window of the request-body floor.
  On HTTP/2 it bounds the request-body floor and a bridged stream's idle
  guard only.
- **Protocol Preference** replaces the tenant's outbound protocol
  preference: **HTTP/2** sends an HTTP/1.1 request upstream over HTTP/2
  through the bridge, **HTTP/1.1** keeps or bridges to HTTP/1.1. It never
  enables a protocol the tenant's allowed outbound protocols exclude, and
  the tenant's bridging control still applies.
- **Spool threshold (bytes)** replaces the tenant's spool threshold for
  the bodies the exchange's body steps hold ([body size](#body-size)),
  not for the response of a [Request](plugin-request.md) step's call.
- **Large bodies** replaces the tenant's
  [**Large payload file storage**](tenant-settings.md#recording) domains:
  how a body over the inline threshold (64 KB unless the installation
  sets another), and the copy a body step rewrote, is recorded. **Record
  in full to a file** (`file`) keeps the whole body in the body storage
  directory, so the [preview](#previewing-against-the-recorded-exchange)
  can run on it; **Record the first part only** (`truncate`) keeps its
  first 64 KB, even for a listed domain. Only what is recorded changes.
- **Add Server-Timing** replaces the same switch on a
  [reverse site](reverse-proxy.md#trace-and-timing-headers): **On** adds
  the proxy's timings to the upstream's responses, **Off** leaves them
  out, whatever the site says. It has no effect on forward-proxy
  traffic, and an answer a pipeline gives carries none.
- **Pipeline call traceparent** replaces the tenant's
  [setting of that name](tenant-settings.md) for the calls
  [Request](plugin-request.md) steps make after this step, in this
  pipeline, in the pipelines after it and in After sections. A Request
  step's own **Send traceparent** choice still decides for that step; left
  to a Configuration step, it names this setting's value, **always** or
  **never**, in its **From Configuration** choice.
- **Record exchange** **Off** keeps a served exchange out of the
  [**HTTP**](app:/monitor?monitor_tab=http) tab and the exchange table:
  no row, no bodies, no pipeline executions; a row the monitor showed
  while the request was being read is removed when it completes. The
  exchange still counts in the
  [**Metrics**](app:/monitor?monitor_tab=metrics) tab, not against the
  tenant's recording rate limit. An exchange that failed or was aborted
  is recorded anyway, so a failure is never hidden.
- **Record execution** replaces the compile option **Record pipeline
  executions** (always on for pipelines that are not compiled): whether
  the exchange's rows in the
  [Executions](app:/pipelines?pipelines_tab=executions) tab are
  recorded. Nothing is recorded while **Record exchange** is off.
- **Response decompression** replaces the tenant's setting of whether a
  compressed response body is recorded decompressed. Only what is
  recorded changes.
- **Redact headers** and **Redact query parameters** add names, compared
  without regard to case, to the tenant's
  [redaction](recording.md#redaction) lists: their values are stored as
  `[REDACTED]` wherever the exchange keeps them (headers, the URL and
  query, the request as it was before the pipelines, the executions).
- **Redact request body** and **Redact response body** add regular
  expressions to the tenant's body patterns, for that side only: every
  match is stored as `[REDACTED]`, in the body, a body kept in a file
  and the copy a body step rewrote. A pattern that does not compile is
  refused on save; body redaction's size limit applies as to the
  tenant's patterns.
- **Error answer detail** replaces the tenant's **Pipeline error detail**
  for the [error answer](#the-error-answer) the exchange sends when a
  step that runs after this one fails and nothing handles it, in this
  pipeline, the pipelines it calls, the pipelines after it and the After
  sections. It may be lower than the tenant's (a public pipeline on a
  tenant at **Full** can tell its clients nothing) or higher. A failure
  before the step ran keeps the level of the environment the request
  runs in, if that sets one, else the tenant's; one not raised by a step
  (the pipelines could not be read, an access block refused the client)
  keeps the tenant's level. A catch or On error reading `error.answer` sees the answer at
  this level.
The four redaction lists apply whether the tenant's own redaction is on
or off. On a WebSocket handshake they cover the handshake and the messages
after it: **Redact request body** what the client sends, **Redact response
body** what the upstream sends.

A value the plugin cannot read is refused on save; a stored one
(written by hand, or from an older release) is listed in red in the step
and ignored until you pick a value. When several Configuration steps
set the same key, in one pipeline or across nested ones, the last one
to run wins, key by key: the later step in a pipeline, and the inner
pipeline over the outer one, so a more specific pipeline overrides a
general one around it. The redaction lists are combined instead: an
inner pipeline can add a redaction but never drop one an outer pipeline
asked for. An [environment's settings](variables-and-auth-profiles.md#environments)
are the same fields, beneath every step: a request that runs in the
environment starts from them, and a step that sets a field replaces the
environment's value for the requests its pipeline matches. A tenant running
compiled pipelines must recompile before a change takes effect. The
[Executions](app:/pipelines?pipelines_tab=executions) tab lists the
overrides each step contributed to a request.

### Plugin settings

**Plugin settings**, under the proxy settings, sets other plugins'
settings once for every request the pipeline matches, instead of in
each of their steps: a base URL, a key, a limit. **Add plugin** lists
the installed step plugins; pick one, then **Add setting** for each of
its settings to set (a plugin with none to offer has only its
[step defaults](#step-defaults)). Each is drawn as the plugin
takes it: a choice as a list, on/off as **On**/**Off**, a number, a
line of text, a list of entries one per line, anything else as JSON.
The trash button removes a plugin's settings, the cross one setting; a
setting added and left empty sets nothing.

A plugin step that leaves such a setting empty runs with the value of
the last Configuration step that ran before it in the exchange: the
later step in a pipeline, and an inner pipeline's over an outer one's.
A step's own value always wins.

In a step's own editor such a setting says so when empty, with the value
the step runs with in brackets:

- A field reads **From Configuration (60)**.
- A choice starts at **From Configuration (GET)**, which leaves the
  setting to the Configuration step. Picking the default itself
  (**GET**, **Off**) stores it, so the step keeps it whatever a
  Configuration step sets.
- When Configuration steps set the setting, the brackets name their
  values, then the plugin's default (**From Configuration (5000 or
  30000, else 60000)**).
- The default is left out when one of those Configuration steps always
  runs before the step: one of this pipeline's at the top of a section,
  outside any container, for a step that is not in **On error**. Such a
  step overrides what ran before it, so the brackets then also leave out
  the values of this pipeline's earlier Configuration steps and of the
  pipelines around this one.

Which value applies depends on the request, so hovering an empty field
lists each value with the pipeline, host, conditions and step it comes
from.

In this pipeline the Configuration step `defaults` stands at the top of
Before, so it always runs before `notify`, whose method is left empty:

```yaml
before:
  - id: defaults
    plugin: configuration
    configuration:
      plugins:
        request:
          method: POST
  - id: notify
    plugin: request
    configuration:
      url: https://audit.example.com/events
```

The method of `notify` reads **From Configuration (POST)**. With
`defaults` inside a Choice branch instead, it may not run, and the
method reads **From Configuration (POST, else GET)**, GET being the
Request plugin's default.

A required setting left empty, such as a Request's URL, says that a
Configuration step must set it: without one the step fails with
`not_configured`. Saving the pipeline warns about such a step when no
Configuration step sets that setting in any of these places:

- before it in the pipeline;
- in a pipeline around it;
- in a pipeline that calls it, before the Call or For each step that
  calls it.

Two cases do not count:

- A Configuration step in one branch of a Choice does not count for a
  step in another branch, which never runs after it.
- An Async step's run passes no settings on: a Configuration step
  outside an Async step does not count for its inline steps, and a
  pipeline that only starts this one from an Async step does not count.

Under its own editor a step lists, under **Set by Configuration steps**,
every Configuration step of the tenant that sets one of its plugin's
settings, setting by setting: the pipeline, linked to its editor, the
host and conditions it matches and the step's id. This pipeline's own
come first, as you are writing it, and only those before the step: a
Configuration step after it never fills it. For a step in **Before**
that runs on the request head (no step before it in Before works on the
request body), the list also leaves out the pipelines after this one in
priority order: a pipeline inside this one runs its Before only once
this one's request head is done, so its values reach only the steps
that run later. A private pipeline and one this pipeline calls, directly
or through a pipeline it calls, stay in the list, since they run where
they are called. Priority and Name count
as you are editing them. Which of them fills the
setting depends on the request, so the list says where a value may come
from, not which one applies. The other pipelines are read again every
half minute while you edit. A setting the step holds a value for says that its own value
wins. Disabled steps, disabled pipelines and step defaults are left
out. For a value every request of the tenant
gets, put the Configuration step in a pipeline that matches everything
and runs outermost (the lowest priority number, Implementation
**Continue**); a pipeline inside it can set its own.
[Rate limit](plugin-rate_limit.md#one-rate-for-the-tenant) shows such a
pipeline giving every Rate limit step of the tenant one rate.

Which settings a plugin offers is up to the plugin. Some apply to one
side only: a Configuration step's **Response check** `skip` for
[Validate API definition](plugin-validate_api.md) turns its response
checks in After off for the requests it matches, while its request
checks still run, and **Request check** does the same for the request
checks; `skip_head` and `skip_body` turn off only the head's checks or
only the body's ([Turning checks off by
environment](plugin-validate_api.md#turning-checks-off-by-environment)).
The step's list under **Set by Configuration steps** leaves out a
setting its side does not take. Never one that
decides what the step reads, writes or runs (a location, a To list, a
script, a list of operations); a setting marked **Configuration only**
is set here and nowhere else, such as a key the plugin's steps never
hold themselves. A value holds text and `{{NAME}}` or `{{secret.NAME}}`
[tenant variable](#tenant-variables-and-secrets) references, never a
`${…}` template, and is checked against the setting on save: a number
that is not whole, a choice the setting does not offer or JSON that does
not parse is refused at the step. In the step's settings over the API
and MCP it is the `plugins` key:

```json
{"plugins": {"request": {"url": "{{ORDERS_URL}}", "method": "POST"}, "fail": {"status": 418}}}
```

### Step defaults

Under each plugin in **Plugin settings**, **New steps in this
pipeline** holds what a step of that plugin starts with when you add
it to this pipeline: its **On error** (**Fail** or **Continue**; **The
plugin's own** leaves the plugin's choice) and its **Timeout** (1 to
600000 ms; empty leaves the [default](#timeouts-and-the-deadline)).
Any step plugin may have them, one with no settings to offer too.

They only fill in a new step, as if you had picked the values yourself;
a step that exists keeps its own, and nothing reads them while a
request runs, so changing them changes no step and recompiles nothing.
A step counts as new however it is added: the **Add step...** picker,
the flow, the Parallel and Text layouts, or the assistant and MCP
tools. In the Text layout the text shows a typed step's values as soon
as the change lands. An imported pipeline, a release, **Edit a copy** of a recipe and
a pipeline restored from history keep the values they carry.

They come from this pipeline's Configuration steps that always run:
those in Before, Implementation and After, also inside a Try or around
container, but not inside a Choice, a catch or On error, and not a
disabled one. When several set them, the last one in the flow wins,
value by value. A pipeline around this one does not count: which
pipelines run around it depends on the request.

When you change a default and steps of that plugin in the pipeline
still hold the old value, the plugin's group says how many (**2 Request
steps in this pipeline hold the old timeout**) and offers **Apply to
steps…**. It lists those steps with their value now and after, and
the pipeline's tests. A step on the old default or on none is ticked;
a step whose value was chosen for it is listed unticked, and its value
**stays** unless you tick it. **Apply**
changes the ticked steps in your draft; **Save** saves them with the
Configuration step as the pipeline's next version.

Over the API and MCP they are the `step_defaults` key of the plugin's
entry, checked on save like the rest:

```json
{"plugins": {"request": {"url": "{{ORDERS_URL}}", "step_defaults": {"on_error": "continue", "timeout_ms": 8000}}}}
```

## How pipelines nest

Pipelines are sorted by **Priority**, lowest number first; pipelines with
the same priority run in name order. Every pipeline that matches the
request, as the pipelines before it left it, runs inside the one before
it, like layers:

- Before runs outer to inner: the first matched pipeline's Before, then
  the next one's, and so on, as long as each one's Implementation is a
  Continue;
- a pipeline whose Implementation is an Upstream, or its own steps, ends
  the matched pipelines: the ones after it are not applied;
- behind the innermost Continue is the upstream (or the proxy's 404 on a
  site with no upstream); an Upstream calls the upstream itself, and an
  [implementation of its own](#an-implementation-of-its-own) makes the
  response;
- After then runs inner to outer: the innermost pipeline's After first,
  the outermost's last. An outer pipeline's After steps therefore see
  what the inner ones made of the response.

A step in Before that answers (a Respond) ends the request sides there;
that pipeline's After is skipped, and the After steps of the pipelines
outside it still run on its answer. A step in After that answers
replaces the response, and the outer After steps run on the answer.
Every pipeline that matched is listed on the exchange.

Steps that check the request body (a Validate API or Validate JSON
step in Before) run once the body is in, after the steps that only read
the request's head; a Validate API step checks the head first, where it
stands, so a request whose path, query or headers do not match is
refused before the inner pipelines run. When an outer pipeline has such
a step and an inner pipeline answers by itself (a Respond in its Before,
or an implementation of its own), the answer waits for the outer check,
even on a request with no body: a request the check refuses gets the
check's error, never the inner answer.

```mermaid
flowchart TB
  R[Request] --> A1[Outer pipeline: Before, then Continue]
  A1 --> B1[Inner pipeline: Before]
  B1 --> U[Inner Implementation: Upstream, Continue to the upstream or the proxy's 404, or its own steps]
  U --> B2[Inner pipeline: After]
  B2 --> A2[Outer pipeline: After]
  A2 --> C[Client]
```

### Inner parameters

A pipeline can declare its **parameters** (`parameters`, the
**Parameters** panel below Labels), like a function signature: each
with a name (a letter or `_`, then letters, digits and `_`, at most 64
characters), required or optional, a type (`text`, the default,
`number`, `boolean` or `json`), a default for an optional one and a
description; at most 32, each name once. A `json` parameter may name a
[stored schema](pipeline-schemas.md#a-schema-for-a-json-parameter) that
every value passed must match. The kind says who fills it:
`input` (**From the caller**, the default) is passed by a Call step or
a script's `pipeline.call` ([declared parameters](plugin-call.md#declared-parameters)),
and `inner` (**From the inner pipelines**) by the pipelines inside a
wrapper. Both are read the same way, as `input.<name>`, and once a
pipeline declares parameters its steps may read only those.

A wrapper, a pipeline whose Implementation is a Continue, often builds
one answer from what each endpoint inside it found: a shared health
answer, a timing header, an audit record. Variables could carry such a
value, but nothing would say which endpoint owes which value, and a
typo in a name would pass silently. Instead the wrapper declares an
**inner parameter** and the endpoint fills it:

```yaml
parameters:
  - name: health
    kind: inner
    required: true
    type: json
    description: the dependency checks this API made
  - name: path
    kind: inner
    default: /
```

Only a pipeline whose Implementation is a Continue has inner
parameters. The pipeline inside writes one with a To row to the target
**Outer pipeline parameter**, whose name field suggests the inner
parameters the wrappers around it declare:

```yaml
targets:
  - output: body
    to:
      in: outer
      name: health
```

The target is write only and takes no path; its old name `wrapper` is
refused on save and import. The wrapper reads the value once the
pipelines inside have answered (in After, On error, or a catch of a Try
around the Continue) as it reads any parameter: the source
`{in: input, name: health}`, `${input.health}` in a template, an
**Input** condition, and `input.health` in a script. It reads the value
converted to its type, or the default when no pipeline inside wrote it.
An inner parameter is not a variable: `vars.health` is another value.

The save checks both sides against the tenant's other pipelines. It
compares the wrapper's match with each later pipeline's: hosts,
methods, and a literal path against the wrapper's path conditions are
decided. A template with parameters is read with ordinary values in
them (a number, a plain word): when none reaches the wrapper it does not
match (`/parts/{id}` is not inside a `/health$` wrapper, though an id
spelt `health` would be), and otherwise it **may match**. Two regexes, a
header or query condition, or a pipeline with no path condition inside a
wrapper that has one (a catch-all, such as a not-found pipeline) **may
match** too.

- The wrapper's save refuses inner parameters on a pipeline without a
  Continue, reading a name it does not declare (`input.helth`) and
  reading an inner parameter before its Continue, and warns about each
  endpoint that matches it and does not fill a required one. Endpoints
  that may match are not warned about.
- An inner pipeline's save refuses writing an Outer pipeline parameter
  that no wrapper which matches or may match it declares, and writing it
  from an After step that works on the response body, or one after such
  a step: by then the response head has reached the wrapper. It warns
  when a wrapper that matches it has a required inner parameter it does
  not fill, and when two wrappers declare one name as different types.
- A caller's save refuses a Call step that passes an inner parameter.
  A Call skips the called pipeline's Continue, so a called wrapper reads
  each inner parameter's default, or nothing when it has none.

At run time the check happens when the response comes back through the
wrapper's Continue from an endpoint that fills any of its inner
parameters: a required one missing (a Choice skipped the step that
writes it) or a value that does not convert fails the Continue with
`input_error`, naming the parameter and the endpoint, before the
wrapper's After runs. A Try around the Continue catches it; otherwise
the wrapper's On error handles it. Not checked, so the wrapper reads its
defaults: an endpoint that fills none of them (a catch-all answering
404), an answer from the upstream behind a Continue or from a step
before a pivot, and a failure inside. Writing `""` gives a value; a
script returning `nil` writes nothing.

In the editor, a Parameters row's **Kind** offers **From the inner
pipelines** when the Implementation is a Continue. Below the panel a
wrapper lists the endpoints that can run inside it, each marked
**matches** or **may match** with whether it fills each inner parameter,
and every pipeline lists the wrappers around it and their inner
parameters. In the preview's
[Inputs from other pipelines](#inputs-from-other-pipelines), **From the
inner pipelines** lists what the pipelines inside wrote as
`outer.<name>`.

The [match tester](#the-match-tester)'s MCP tool says, for a sample
request, which wrapper has which inner parameter and whether the
endpoint the request reaches fills it (`inner_parameters`);
`get_pipeline` lists a wrapper's endpoints and an endpoint's wrappers
with their inner parameters and what each fills.

### Renaming parameters, context and stores

Renaming an input or inner parameter in the Parameters panel, on the
canvas or in the editor, takes the pipeline's own reads along as you
leave the field: its `${input.<name>}` templates, **Input** sources and
conditions, and a script's `input.<name>` name the new one, in the same
change, once the new name is valid and nothing in the pipeline reads it
yet. Renaming a name in the Context panel does the same for the
pipeline's `${context.<name>}` templates, **Context** sources and
conditions, a script's `context.<name>`, and the steps that write it.
A rename is the same entry with another name: it stays where it is and
keeps its kind and type. An entry moved and renamed at once, removed and
added again, or given another type is not followed.

A step that writes a variable or a store works the same way: give its
**To** row's variable, or a Store step's store when it puts or updates,
another name, and the pipeline's own reads of the old name follow, the
step's own script included, once no other step writes the old name and
nothing uses the new one yet. Typing a new name into a script's text
moves nothing: the script says what it reads. A variable stays in its
pipeline, so renaming one asks about no other pipeline.

When you save, the other pipelines that use the old name are put to you
one at a time, before anything is saved:

* for an input parameter, the pipelines whose Call or For each steps
  pass it;
* for an inner parameter, the pipelines that can run inside this one
  and fill it;
* for a context name, the pipelines that can run inside this one and
  read it, and the pipelines those call that read it;
* for a store, every other pipeline that reads or writes it.

A renamed store starts empty: the values kept under the old name stay
there, and so do its store settings. The question says so above the
pipelines.

Callers come first, then the pipelines inside, then the ones sharing a
store. Each shows the steps that
change, what each does with the name (passes, fills, reads, writes), the
old name and the new. **Yes** updates that pipeline in the same save;
**No** leaves it on the old name, and that pipeline's checks then say
so: a caller passes a parameter this pipeline does not declare, an
endpoint fills an inner parameter no wrapper has, a pipeline reads a
context name nothing declares or a store nothing writes. **Summary** lists your answers, and
**Save** writes this pipeline and every Yes together, or none of them: a
pipeline whose checks refuse the change is named with their message,
nothing is saved, and **Save without** it answers No for it. A pipeline
someone saved since you were shown it is shown again, with nothing
saved. **Save only this pipeline**, on every step, saves this pipeline
alone.

A step lists what the save cannot be sure of, and leaves the decision to
you:

* a step that calls the pipeline from a script (`pipeline.call`) passes
  a table the proxy does not read: the step is named and its script left
  as it is;
* a pipeline whose host or conditions only overlap this one's may run
  inside it for some requests and not for others;
* a pipeline that reads the context because a pipeline inside calls it
  reads the context around whoever calls it, which may be another
  pipeline;
* a pipeline that also runs inside another pipeline declaring the same
  name;
* a script that reads the whole `context` table, or whose text cannot be
  rewritten safely, is named and left as it is.

When someone has unsaved changes to an affected pipeline, its step says
who, with **Carry the rename into the draft too**, ticked. Ticked, their
draft takes the new name in the same save, shown in its activity as your
change, and stays on the saved version: they are not asked to take the
saved version or overwrite it. Unticked, the draft is left as it is and
they get that question, as after any save made elsewhere. A pipeline not
created yet whose draft uses the name is a step of its own, and Yes
renames its draft.

An agent saving over MCP (`commit_editing_session`) is answered with the
affected pipelines instead, `committed: false`: `renamed` lists the names
with their kind, and `affected` each pipeline with the places it would
change and its notes. It saves when it calls again with `update`: `all`,
`none`, or the ids of the pipelines to update, comma-separated;
`carry_into_drafts` (true unless set false) carries the rename into their
drafts.

### Context

Inner parameters carry a value outward, from the pipelines inside to
their wrapper. **Context** carries one inward: a value a wrapper
establishes for the request, such as a request id or the time the
request arrived, that the pipelines inside it and the pipelines they
call read without each passing it on. The pipeline that owns a name
declares it (`context`), one entry per name with a type and a
description:

```yaml
context:
  - name: request_id
    type: text
    description: "X-Correlation-ID, else the proxy's request id"
```

Names and types follow the rules for parameters, at most 32 per
pipeline, and a name is a parameter or context, not both. There is no
`required` and no default: a value the owner did not write reads as
missing. The owner writes a value once, with a To row (or a step's
target) to **Context**, from a Before step that works on the request
head:

```yaml
targets:
  - output: body
    to:
      in: context
      name: request_id
```

The value is converted to the declared type and holds at most what a
variable may. A write takes no path. A second write of a name already
set fails the step, and the first value stays. The execution lists
what the step wrote, redacted as a variable is.

Every pipeline entered after the owner reads the value, however deep,
and so do the pipelines they call and the owner's own later steps,
After included: the source `{in: context, name: request_id}` (with an
optional `path`), `${context.request_id}` in a template, a **Context**
condition, and `context.request_id` in a script (a copy: changing it
changes nothing for the next reader). A pipeline outside the owner
reads it as missing. Context is not a variable: `vars.request_id` is
another value.

The save checks:

- **The owner's save** refuses writing a name it does not declare,
  writing from anywhere but Before (Implementation, After, On error, or
  a catch around the Continue), writing from a Before step that reads
  the request body (it runs once the pipelines inside have started), and
  two steps writing one name; two branches of one Choice may each write
  it, as only one runs.
- **Against the tenant's other pipelines**, a read of a name no pipeline
  declares is refused, so `${context.reqid}` is caught when it is
  written, and so is declaring a name that a pipeline around this one,
  or inside it, declares too: one pipeline owns a name. A read of a name
  that no pipeline around this one, nor around a pipeline that calls it,
  declares warns: it reads as missing. A wrapper that may match is
  enough to keep the warning away.
- **An import** checks the reads against the declarations of the
  pipelines it brings and those of the tenant, together, and refuses a
  pipeline that reads a name neither declares; the warning is not
  given on an import.

Export, import and the MCP tools keep `context` like the other fields
of a pipeline.

In the editor, the **Context** panel under **Parameters** declares the
names, a row each with its name, type and description; a line under it
names any context a step writes that the panel does not declare. In a
step's From and To pickers, **Context** is a source everywhere, and a
To place only while the pipeline declares a name. In the nesting lists,
a wrapper's row shows the context it declares, with the names this
pipeline reads marked, and on a wrapper each endpoint's row shows the
names it reads. The step outcomes list what a step wrote as
`context.<name>`. The preview's **Context** group holds the values the
pipelines around this one would have written: the names those wrappers
declare and this pipeline's steps read, with the value an outer
pipeline recorded on the previewed exchange when it is shown unmasked,
else empty. Change a value, add or remove a row; an empty value passes
nothing.

The [flow view](#the-flow-view) shows the same thing: the
[Summary](#the-summary) lists the names the pipeline declares, and each step shows
the context it writes (`→ request_id`) and reads (`← request_id`).

## The pipelines list

The [**Pipelines**](app:/pipelines?pipelines_tab=pipelines) tab of the
[Pipelines page](app:/pipelines) lists the tenant's pipelines.
[**New Pipeline**](app:/pipelines/new/flow) opens a new pipeline in
[the flow view](#the-flow-view) as a
[Workbench](workbench.md) tab, **Export** opens the
[export page](import-export.md#choosing-what-to-export) with every
pipeline ticked and **Import**
leads to the [import page](import-export.md#importing). The toolbar's
first line narrows the list by **Name/Description** (a substring of
either), **Pattern** (a substring of the host pattern), **Status** and
**Pivot** (**Continue**, **Upstream** or **Own steps**); a filter in use
has an amber border. **Clear** resets those
four; label chips have their own **Clear all**. The refresh button reads the
list again, with its page, sort and filters kept; the list also
[updates on its own](#when-someone-else-changes-a-pipeline).

**Run all tests** runs every pipeline's tests and stores the run; each
pipeline then shows how its tests fared. See
[Stored runs](pipeline-tests.md#stored-runs).

### Grouping and filtering the list

**Tree** is the default view. It groups pipelines by a key you pick: the
synthetic keys `host` (a `host` label when the pipeline has one, else the
host pattern; the default) and `name`, plus every label key your pipelines
carry. A private pipeline's pattern is `*`, so a `host` label is how it
sorts under the host it serves. The **Pipelines** field of the
tenant's [**Tree views**](tenant-settings.md#tree-views) card replaces
the `host` default, keeping only keys your pipelines carry. The tree
holds every matching pipeline; a group of more than fifty shows the
first fifty and **Show 50 more**.

The levels:

- **+ Add level** nests another key below; pipelines without the key
  gather under **(no key)**.
- Opening a group whose only child is such a **(no key)** level opens
  that level too, on down to the first level with a choice in it, and
  opens the pipeline at the bottom when it is the only one.
- With more than one key, drag a pill to change the nesting order.
- **Collapse all** folds the tree, and Alt-clicking a chevron folds or
  opens a whole branch.

The tree is one list with a header row, so each kind of figure is read
straight down. A group row shows the key and its value, then **Tests**
(**2 failing**), **Updates** (the tests with updates to review),
**Pipelines** (how many it holds), its on/off switch and a ⋮ menu.

- The switch is on when every pipeline under the group is enabled, and
  its knob sits halfway along the off track when only some are (pointing
  at it says how many, "2 of 3 on"). A click enables them all, or
  disables them all when they already are.
- The menu has **Run tests**, **Schedule tests…**, **Review N failures**
  and **Review N updates** (see [pipeline tests](pipeline-tests.md)),
  **Enable all**, **Disable all** and **Delete all N pipelines**, which
  asks for confirmation.
- A toast reports the outcome.

A pipeline's row shows the priority as `P100`, the name, the host
pattern and a **private** or **Continue** badge when it applies, then
how its tests fared, its switch and a pencil to edit it. Its ⋮ menu has
**Send a request…** (not on a private pipeline; see
[replaying](replay.md#replaying-from-a-pipeline)), **Match tester** (see
[the match tester](#the-match-tester)) and **Delete**.

The sidebar has quick filters under the section's lists: **All
pipelines**, **Failing** (a test failed), **Updates to review**,
**Drafts** (unsaved changes) and **Disabled**. Each says how many
pipelines it leaves within the filters above the list, narrows the tree
or the table to them, and is kept in the address. One with nothing to
show is dimmed.

**Needs attention**, over the list while a test fails or has updates,
says how many tests. **Show only** with **N failing** or **N updates** narrows
the list to the pipelines of those tests, as **Failing** and **Updates to
review** in the sidebar do, and in the tree opens the groups on the way to
them; a group's own count does the same for that group. While the
tree is narrowed, a group's counts, switch and **Delete all** are about
the pipelines shown. **Show all** brings the rest back, with the groups
open as they were; so does fixing the last one.

Clicking a label in a pipeline's expanded details, in either view, adds a
`key: value` chip under **Labels:** that narrows the list to pipelines
carrying it; each further label narrows it more. × on a chip removes that
one and **Clear all** removes them all.

**Table** shows twenty pipelines per page with **Name / Description**,
**Pattern**, **Priority**, **On** (the pipeline's on/off switch),
**Pivot** and **Tests** (the latest [stored
run](pipeline-tests.md#stored-runs) of its tests); narrow windows drop
columns, and with a column per environment the table scrolls sideways. The pencil at a row's right end opens the pipeline's flow
without expanding the row. Under the name, one badge per step names
the step id and the plugin in step order, such as **rewrite-1 ·
Rewrite**; hovering it shows the plugin's one-line summary of the
step's settings ("1 request transformation", "retry_policy safe,
timeout_ms 30000") and the step's description. A step that is not
applied is grey and says why: disabled or not installed.
Every column header sorts; the default order is priority ascending.

While **Allow body transformations** is off for the tenant, a pipeline
with a step that works on a body carries a badge beside its name, in
the table and in the tree: **Body steps fail** when its
[**Over the limit**](#body-size) is **Refuse** (its body steps fail with
`body_unavailable`), **Body steps skipped** when it is **Bypass** (the
body goes on unchanged). Pointing at the badge says why. A pipeline
with head steps only has none.

Expanding a row shows how the pipeline is doing; its settings and steps
are the [flow](#the-flow-view)'s to show. At the top, **Matches** gives
the host pattern and each condition in one line. In the table it sits
beside the row's buttons: **Edit** (its flow; **View pipeline** for a
member who may not edit), **Send a request…** (not on a private
pipeline), **Match tester**, **Save as recipe…**
on a pipeline with [pipeline tests](pipeline-tests.md) (it opens the
recipe editor filled in from it; see [Recipes](assistant.md#recipes))
and **Delete**. Where the row is too narrow for them, they are in an
**Actions** menu instead. A tree row has all but **Save as recipe…**
itself. A description cut short in the row shows in full when
you point at it. Then:

- **Labels:** each label as a chip that filters the list (above).
- **Last 24 hours**: tiles with how many exchanges the pipeline applied
  to and how many of them failed (with the share), its steps' p95 time
  on the request and the response side, and the steps that ran past
  their timeouts, and how many runs of its Async steps' own steps failed
  (only when some did), from the same figures as the
  [**Metrics**](app:/monitor?monitor_tab=metrics) tab, beside a bar per
  hour showing the matches, the failed part in orange on top; hover a
  bar for its hour and counts. A day without a match says "No matches
  in the last 24 hours." Every exchange counts here, recorded or not. With
  metrics off (not licensed, or collection switched off) it says so
  instead.
- **Recent executions**: the five newest recorded executions in the
  last day, with when, the method and path, **OK** or **Failed** (with
  the error), how long the pipeline took and **Open**, which opens the
  flow on its **Executions** tab previewing that exchange. **All
  executions** opens that tab. The runs of its Async steps' own steps
  are not listed here (a tile counts the failed ones), nor timed below.
- **Slowest steps**: the five steps with the slowest median own time
  per execution across the newest fifty recorded executions in the day
  (a step in a **For each** adds up its passes), with their slowest time
  and **Runs**, the executions it ran in.
- Its [connected exchange and last
  match](#connected-exchange-and-last-match), its **ID** with a copy
  button, and its created and updated times in UTC.

### Enabling, disabling and deleting pipelines

One pipeline: its switch, on a tree leaf or in the table's **On**
column, and **Delete** in the expanded row. A disabled pipeline's row
is dimmed in both views. Many pipelines: the switch on a group's row in
the tree, and **Delete all** in its ⋮ menu, the last after
a confirmation. Creating, changing and deleting pipelines needs the
`developer` or `tenant_admin` role, in the application, over the JSON:API and through
the MCP tools. Other members read: they see the list and the
executions, **Match tester** and **Export** work, the expanded row's
**Edit** reads **View pipeline** and opens the pipeline read only, the
switches show whether each pipeline is on but cannot be clicked, and
**New Pipeline**, **Import** and the delete controls are not shown. Deleting a pipeline deletes its rows on the
[Executions](app:/pipelines?pipelines_tab=executions) tab with it. A
pipeline another pipeline [calls](plugin-call.md) is not
deleted: the refusal names the callers; disable it instead, or remove
the calls first.

The view, grouping, expanded rows, filters, label chips, sort order and
table page are kept in the URL, so a bookmarked or shared link opens the
list the same way, and closing the editor returns to it; a page past the
end opens the last one. A disabled
pipeline is skipped by the interpreted engine at once; a compiled
version keeps it until recompiled.

## When someone else changes a pipeline

The [**Pipelines**](app:/pipelines?pipelines_tab=pipelines) list follows
the tenant's pipelines while it is open. When a pipeline is created,
saved or deleted anywhere else (another member, an assistant, the
JSON:API, an import, a version restore), the list reloads the page you
are on, with its sort, filters, grouping and page kept, and shows what
changed; writes that come close together are gathered into one reload
within a second.

- **A changed row on the page** pulses once and keeps an amber dot
  beside its name. Point at it for who and how long ago: "Changed by Bo
  · 12 s ago", "Created by Bo · just now", "Changed by you (assistant)",
  "Changed by you (another tab)", or "Changed by the system" when no
  person is behind it. The dot goes when the pointer leaves it, and
  after five minutes on its own.
- **In the tree**, a changed pipeline inside a collapsed group pulses the
  deepest group you can see; expand it to find the dot.
- **Changes the page does not show** (on another page, or filtered out)
  are counted in a chip above the list, "2 changed — not on this page".
  Click it for the list, newest first: the name, who and when, and a
  link to the editor; a deleted pipeline is struck through, without a
  link, and a pipeline changed twice counts once. The chip's ✕ dismisses
  it; a change of page, sort, filter, grouping or view starts it afresh.
- **A deleted pipeline you could see** leaves the list, and a
  notification says who deleted it ("Bo deleted 'orders'", or "Bo
  deleted 3 pipelines"). Nothing is kept: nobody on another page is told.
- **Many changes at once.** More than 20 pipelines in one go (an import,
  a group action) reload the list once with a single notification, "300
  pipelines changed by Bo", instead of marking each row.

What you do on the page yourself is not marked (toggling, deleting, the
group actions, saving in the editor opened from the list); your other
tabs mark it as "you (another tab)". While the **Executions** tab is
shown the list waits, and catches up when you go back. With the
operating system's reduced-motion setting the row is outlined instead
of pulsing.

## The match tester

**Match tester** checks whether a pipeline matches a request, without
sending anything. It opens a modal with a request to run through the engine:
**Protocol** (HTTP or HTTPS), **Method** (GET, POST, PUT, PATCH or
DELETE), **Host** (pre-filled with the host pattern), **Path** (the
pipeline's first path condition, or `/test`), **Query Parameters** and
**Headers**, one `Name: value` per line, pre-filled with the Host header.
What cannot appear in a URL is percent-encoded as a client would send it,
so a path template's `/orders/{id}` matches as it stands, with `{id}` itself
as the parameter's value; put a real value there to see steps use it. The
client address is always `127.0.0.1`. **Check match** uses every enabled
pipeline of the tenant in the tenant's current mode, so an active
compiled version answers for its compiled pipelines, not for an edit you
have not recompiled. Nothing is sent upstream, and nothing is sent by a
step either: the pipelines run as in the
[preview](#previewing-against-the-recorded-exchange), so a
[Request](plugin-request.md) step, in a called pipeline too, says
what it would call instead of calling, and the steps after it run
without its response.

The result starts with **✓ Pipeline matched and applied** when the
engine applied the pipeline under test — its host pattern and conditions
held — whether or not it changed anything, or **⚠ Pipeline did not
match**. Below are the **Original Request** and the **Transformed
Request** after every matching pipeline, **Request Changes** (the URL
change and the headers added, changed or removed, or "The request was
not changed"), and **Matching Pipelines**: every pipeline that matched,
in evaluation order, the one under test marked **(this pipeline)**, each
with its steps' outcomes as on the [Executions](#executions) tab.
**Allowed Methods** lists what `${allowed_methods}` reads for the request
([Answering 405](#answering-405-when-the-path-takes-another-method)), or
says there are none. The MCP
tool `match_test_pipelines` and the API route `POST
/tenants/:tenant_id/pipelines/match-test` run the same check.

The steps run on the request for real, short of sending it: a Store
step reads the store, a variable is filled in. The result shows what
they left as a recorded execution shows it to you: a value read from a
store marked secret as `[secret store value]`, and the headers, query
values and variables the tenant masks masked unless you read the
tenant's data unmasked. The assistant at the **Configuration only**
data access gets which pipelines matched, each step's outcome and the
names of what changed, without the values.

## Drafts and saving

The editor keeps what you change as a draft of the pipeline, on the
server, from the first change on. Close the tab, lose the connection or
come back the next day: [**Pipelines**](app:/pipelines) marks the
pipeline **Draft** (point at the badge for who changed it last), and
opening it shows the editor as you left it, with the note "Unsaved
changes are kept as a draft until you save or discard them". Nothing in
a draft reaches traffic: the proxy runs the saved pipeline until you save.

- **Save** saves the draft as the pipeline's new version and keeps the
  editor open; a new pipeline is created and the flow moves to it.
- Closing the flow's Workbench tab with unsaved changes asks first:
  **Keep editing**, **Discard and close** (the changes are dropped for
  everyone in the draft), **Close and keep the draft** (the changes wait
  in the draft, with the **Draft** badge on the list) or **Save and
  close**; on the flow page the browser asks before you leave
  ([editing in the flow](#editing-in-the-flow)). A new pipeline that was
  never saved has no draft to come back to: closing it offers only to
  keep editing or discard it.
- **Discard draft**, on the "Unsaved changes" line in the editor, and
  **Discard**, beside the **Draft** badge in the list, drop the unsaved
  changes for everyone in the draft and leave the saved pipeline as it
  was; both ask once more. In a new pipeline that was never saved,
  discarding closes the editor.

A draft is never thrown away on its own; deleting the pipeline deletes
its draft.

If the pipeline is saved somewhere else while you edit it (an import, an
assistant using the MCP tools, the JSON:API, a version restore), the
editor says so at once under **Saved outside this editor**, with who
saved it and when (an assistant's save names its API key; your own save
on another page reads "You saved this pipeline on another page"), and refuses
to save until you choose, each asked once more:

- **Take theirs** drops your unsaved changes and loads the pipeline as it
  is saved now.
- **Overwrite** saves your version over it. The other version stays in
  the pipeline's history.

With no unsaved changes in your draft there is nothing to choose: the
editor shows the saved pipeline, marking what changed as it marks another
editor's changes, and the flow shows it too and, in edit mode, says who
saved it. In the flow's canvas, unsaved changes under such a save
show in the editing row with **Take theirs** and **Overwrite**, each
asked once more there; the layout stays as it is. **Overwrite** saves as
**Save** does, so it asks first when the draft renames an input other
pipelines pass. Viewing a recorded execution or an earlier revision,
the row asks you to leave that view first.

A step id the save would refuse, one that is not a slug or that another
step already has, is flagged under the field as you type and keeps the
pipeline from saving until you correct it.

### Restoring an earlier version of a pipeline

Every save records a version of the pipeline, and so does the
on/off switch in the [list](app:/pipelines?pipelines_tab=pipelines).
Every version holds the whole pipeline as that save left it, with its
revision ([a pipeline as it ran](#a-pipeline-as-it-ran)). With the
`version_history` feature licensed, the flow's
[**History**](#history-in-the-flow) tab lists an existing pipeline's
versions, one row per version with its revision, how many fields it
changed and its time. Click a row to draw the pipeline at that revision;
**Restore revision** puts the pipeline back as it
was and records the restore as a new version. Tick two rows to
compare them. Compiled
versions are versioned separately ([compilation status](#compilation-status)).

## Editing together

Several people, and assistants using the MCP tools, can have one pipeline
open at the same time. They all edit the same draft, and each change
shows in everyone's editor as it is made.

- **Who is here.** The editor's heading, which stays in view as you
  scroll, shows a chip for each person in the draft, an assistant with
  a robot icon and the name of its API key; you are not listed, so an
  empty heading means you are alone. Someone who only watches is dimmed.
  Behind a load balancer, someone on another instance shows too, marked
  "on another instance" when you point at the chip, and may appear up to
  half a minute late. A chip pulses when its person joins, and its dot
  pings while they are active.
- **Where they are.** A step's heading names everyone working in it, in
  each person's colour, from the moment they click in the step; the
  lines inside a step (Id & description, Configuration, Advanced) show a
  dot per person, the name when you point at it. Each person's mouse
  pointer moves over your editor as a coloured arrow with their name, on
  the same spot of the same step whatever your window size, and a cursor
  in their colour shows where they are in the field they type in, a
  Script's code included. A collapsed section, step, Choice or Try still
  shows on its heading who is inside it, and for a few seconds what
  someone just did there ("Bob added a step"); where several people are
  in one place, the first shows by name and the rest as "+2".
- **Who is typing.** A field shows who is in it, and "is typing…" while
  someone changes it. Nothing is locked: when two people change the
  same field the later change wins, and the Activity panel shows both.
  A step's settings count as one field, and so does each condition. A
  field you are in shows someone else's change as it comes, as long as
  you have not typed there yourself, and typing in another field never
  sends the old text back. A change to a step someone else has just
  removed is refused and shown on the step.
- **What someone just changed.** A field, condition or step someone
  else changes rings for a moment, labelled "<name> changed this". An
  assistant's changes also show as a notification, "<name> changed the
  description, the settings of tag", with **Show**, which takes you to
  the first of them; changes within a few seconds join the same
  notification. When an assistant announces a longer change, "<name> is
  working on …" stays until its change lands. Where an assistant changed
  something, its chip becomes "<name> changed" and pulses for a few
  seconds; it stays until you click it for what changed, line by line
  (**Show full before/after** for the whole values), and press **Seen**
  (your browser remembers that). A newer change to the
  same place marks it again, and saving the draft clears every mark.
- **Changes in this draft.** Above the Activity panel, a list of what the
  draft changes compared with the saved pipeline: each field, label and
  condition, and each step added, removed, moved, renamed or changed
  (settings one by one), with the old and new value and who made the
  change. It empties when the pipeline is saved. Its heading collapses
  the list; the browser remembers that.
- **Activity.** The **Activity** panel lists the changes to the draft,
  who made them and when, and the saves, also when the pipeline was
  saved somewhere else. Repeated changes to the same thing by the same
  person are one line with a count, and the newest eight show until you
  ask for all. It shows what changed and where, never a value.

Without the licence for collaborative editing, one person edits a
pipeline at a time. Anyone else who opens it is told who is editing and
watches: they see the draft and every change live, cannot change
anything and get no **Save**. When the editor leaves, **Start editing**
lets a watcher take over. The draft, the Activity panel and the notice
of a save made elsewhere work the same with or without the licence.
Members who may not change pipelines always watch. An assistant using
the MCP tools does not count against the one-editor limit: one person
and their assistants can edit together without the licence.

## The Parallel layout

The **Parallel** layout of [the flow view](#the-flow-view) is where a
pipeline is edited as a form, at `/pipelines/<id>/flow` and at
`/pipelines/new/flow` for a new pipeline, where **Create Pipeline** on
a recorded exchange leads. A link with `?step=<step id>` opens the flow
on that step. Its heading stays in view as you scroll and holds the
title and the **Enabled** switch; the flow's own tabs hold **History**,
**Tests** and the other layouts. The switch is
saved with the rest of the form; off, it reads **Disabled · matches no
traffic** and the heading's bottom edge turns amber.

The layout has three columns:

- **Details**: the **Connected Exchange** box
  ([below](#connecting-an-exchange)); **Name** (unique within the
  tenant, up to 255 characters); **Description (Optional)** (up to
  1000); one row of **Priority** (1 to 1000, default 100; lower runs
  first), **Deadline (ms)** (1 to 600000, default 10000;
  [timeouts and the deadline](#timeouts-and-the-deadline)) and **Body
  limit (bytes)** (empty for the tenant's cap, 0 for the proxy's ceiling), each
  with its help behind the ⓘ; **Over the limit** ([body
  size](#body-size)); **Log failures** ([when a step
  fails](#when-a-step-fails)); the [body index](#body-index);
  **Access** ([who may run a pipeline](#who-may-run-a-pipeline));
  **Labels**;
  **Parameters** and **Context** ([how pipelines nest](#how-pipelines-nest));
  and **Match Conditions**: the **Host** (**Any host**, or **Specific
  hosts** with a pattern of up to 255 characters;
  [conditions](#conditions)), the **Private** switch
  ([private pipelines](#private-pipelines)) and the conditions, added
  from **Add condition...**.
- **Pipeline**: the four [sections](#the-sections), **Before**,
  **Implementation**, **After** and **On error** ([steps](#steps)).
- **Preview**: the [preview](#previewing-against-the-recorded-exchange).

A label is a key and a value with **Add**; a blank key is ignored and
the bin removes one. While a new pipeline has no `path` label and a
path condition with **equals**, **template** or **starts with**, a
**Suggested:** chip offers `path:` with that path (an exact one before a
prefix). Nothing is added unless you click it, and a saved pipeline, an
import or the API never gets one.

The double chevron in a column's header collapses the column to a strip
with its name; click the strip to open it again. Where columns stack on
a narrower screen, the control is named (**Hide Details**, **Hide
Pipeline**, **Hide Preview**) and collapses its column to a bar. The
last open column cannot be collapsed, a collapsed column's fields are
still saved, and your browser remembers what you collapsed. Each
column's header (with **Preview against:**) and each section's header
(with its **Add step...** picker) stay in view while the content under
them scrolls.

### Starting from a recorded exchange

**Create Pipeline** in an exchange's **Actions** menu, on the
[HTTP](app:/monitor?monitor_tab=http) tab and in [Search](app:/search),
opens a new pipeline's flow on a pipeline that matches requests like that one: the
request's host as the **Host** (exact, with the port when it is not the
scheme's default), a method condition, a path condition without the
query string, the method and URL as the **Name**, and the
Implementation's default for the door the exchange came in by. Add the
steps it should run; nothing is created until you save. When the
exchange cannot be read, the flow opens on a blank pipeline and says
why. The values come from the request as
the client sent it, before any pipeline changed its host, path or
method, since that is what pipelines match on. An exchange without a
response is as good a start as a finished one. The item is offered only
to members with the `developer` or `tenant_admin` role.

The JSON:API (`POST /tenants/:tenant_id/pipelines/from-exchange`) and
the MCP tool `create_pipeline_from_exchange` build the same pipeline
from an exchange id and create it at once; `name`, `enabled` and
`priority` replace the suggested ones when given.

A pipeline made this way is connected to its exchange
(`source_exchange_id`). The connection is not exported, and retention
may delete the exchange while the pipeline stays; the pipeline keeps a
[copy of it](#the-copy-of-the-connected-exchange) for that case.

### Steps

Each section has a heading, a one-line explanation and its own **Add
step...** picker: the plugins this installation may use (Configuration
only in Before and among the Implementation's own steps; Continue and
Upstream only in an empty Implementation, or in the empty steps of a try
that is its only node, see [the upstream call](#the-upstream-call)),
and, under **Containers**, **Choice** and **Try**. Each list inside a
choice or a try has the same picker. A new node goes at the end of its
list. An empty list says "No steps." and starts folded; the chevron in a
list's header, or a click on its title, folds or opens it, and a folded
list shows how many steps it holds.

A blank new pipeline's Implementation starts empty, and typing the
**Host** does not fill it: pick **Continue**, **Upstream** or own steps
there. A pipeline made from an exchange, or created through the API or
MCP without an `implementation`, starts with the default for where its
requests come in: a single **Upstream** for a host the forward proxy
serves, so the first matching pipeline answers and a broader one does
not join it; a single **Continue** for a host of a reverse site with an
upstream, so it takes its place among the site's layered pipelines; and
empty own steps for a host of a site with no upstream.

New steps start filled in: a Script with a script that returns the body
as it is ([generated from its input](plugin-script.md) when it has
one), a Respond with status 200 and the preview exchange's response
content type, a Transform with its side's ([content
type](#content-type)), a [Request](plugin-request.md) with a `GET` to
`https://` whose response goes to the variable `response`.

Each node is a card headed with its position, its [step id](#step-ids)
and its plugin name, or **Choice** or **Try** (**1. transform-1 ·
Transform**). The header has a drag handle, up and down arrows, an
**Enabled** switch that [disables the node](#disabling-a-step) (the card
turns grey and reads **Disabled**; a disabled choice or try runs nothing
in it) and a bin. Drag a card by its handle to any place of any list,
into or out of a choice or try, and between sections: moving a Rewrite,
Transform or Script step from Before to After makes it work on the
response. A Continue or Upstream cannot leave the Implementation, and a
container cannot be dropped into itself.

The chevron before a card's title, or a click on the title, collapses
the card (a branch or catch folds the same way, then says how many
conditions and steps it holds); a card with an error stays open. The
**⋮** menu beside a section's picker folds or opens a whole section at
once, inside containers too: **Collapse steps** / **Expand steps**,
**Collapse branches & catches** / **Expand branches & catches**, and
**Collapse Id & description**, **Collapse configuration** and
**Collapse advanced** with their **Expand**, which fold that part of
every card and leave the cards open. The menu offers only what the
section's cards have. Your browser remembers the folds per pipeline and
step id; a renamed step starts afresh, an unsaved pipeline keeps
nothing, and a folded section is not remembered.

A body step is marked **streams** when its settings let it change the
body as it passes, without holding it ([streaming](#streaming-the-body)).
In a section with such a step, each other body step is marked **holds
the body**, and pointing at the mark says why ("regex_replace needs the
whole body"). A Script that reads and writes no body is marked **runs on
the head**: it runs before the body arrives. The preview's rows carry the
same marks, though the preview itself always holds the body.

Above the sections, **Reads variables** lists the variables the steps
read: `vars.name` and `vars["name"]` in a script (outside comments),
`${var.name}` in a template, a variable as a From, and a Variable
condition. A name no step of this pipeline writes is marked **not
written here**, and the save refuses it: a pipeline's variables are its
own. A name built while the script runs (`vars[k]`) is not found.
**Reads step outputs** lists the [step outputs](#step-outputs) read, as
`id.output`, and **any step** when a script picks the step at run time.

A card's parts:

- **Id & description**, closed until you open it or one of its fields
  has an error. A new node shows its [default step id](#step-ids) as the
  placeholder. The preview shows each step's description under the step.
- **Configuration**, the plugin's form, open at first: the [Rewrite or
  Transform](#the-rewrite-and-transform-plugins) list (header and query
  manipulations are rows of a name and a value, a name only for
  **Remove**), the [Script](plugin-script.md) source, the
  [Configuration](#the-configuration-plugin) fields, or the fields of
  [Respond](plugin-respond.md) (**Status**, **Content type**,
  **Headers**, **Body source** with the **Body** text or a **From**
  place), [Fail](plugin-fail.md) (**Error
  type**, **Status**, **Message**, **Error target**), [Validate JSON](plugin-validate.md)
  (**JSON Schema**, a parse problem shown under it),
  [Request](plugin-request.md) (**Method**, **URL**, **Headers**,
  **Send a body** with **From**, **To**, **Client**, **Success
  statuses**, **Follow redirects**, **Authorize with the auth profile
  for this URL** and a **Retry** group) or [Call
  pipeline](plugin-call.md). An [Authorize](plugin-authorize.md) step
  has no form: it links to the tenant's
  [**Authorization**](app:/tenants/{tenant}?tenants_tab=authorization)
  section. A Call step's **Pipeline** lists the tenant's other pipelines and
  warns when the called one calls this one back ("Calls back into this
  pipeline …"). No step has a direction field: its section sets it.
- **Advanced**: **On failure**, **on failure: fail** (the default) or
  **on failure: go on** ([when a step fails](#when-a-step-fails)), and
  **Timeout (ms)** on a Script, Call pipeline or Request step. A Script
  step also has its [**Memory limit**](plugin-script.md#memory-limit)
  and [**Starting heap**](plugin-script.md#starting-heap) here. The card's header is badged **on failure: go on** whenever that is set.

A **choice** card holds **Branch 1**, **Branch 2** and so on, each with
its **When** conditions (as the match conditions, without body
conditions, and without response status or headers in **Before**) and
its steps; **Add branch** adds one, **Add otherwise** the removable
**Otherwise** list. A **try** card holds its **Try** list and **Catch
1** and on, each with **Errors** (error types separated by commas or
spaces; empty takes any), **When** conditions, its steps and **Then**:
**Go on** (the steps after the try run) or **Propagate**. **Add catch**
adds one.

### Steps whose plugin is not available

A step naming a plugin that is not installed says so and must be
removed before the pipeline can be saved. On traffic, a step that cannot
be prepared (its plugin is not installed or is turned off, the plugin
refuses its stored settings, or an API definition or registry schema it
names is gone) does not run: the request fails there with
`step_unavailable` under the step's error policy, or the step is skipped
when its **on failure** is **go on**. So that this does not come as a
surprise, turning a plugin off or removing its package lists the steps
it would stop first and asks
([Plugins](plugins.md#turning-a-plugin-off-for-every-tenant)). An API
definition that a step names, in the stored pipeline or in its released
revision, cannot be deleted or renamed, and neither can a registry schema
a stored step names: the refusal names the steps. A release keeps the
schema revisions it pinned, so deleting a schema never stops a released
step. Every installed plugin can be
added whatever the installation's licensing: a step that needs
something licensing withholds fails when it runs, as a
[Resource lookup](plugin-resource_lookup.md) step does with
`resource_error` when resources are not covered.

### Stored entries a step no longer takes

A step saved by an older release can hold an entry the plugin refuses
today: a Rewrite type it no longer takes, an invalid header name, a
Configuration value it cannot read. Traffic skips that entry and applies
the rest; a step with no usable entry left is not applied. The editor
names the skipped entries under the step ("1 entry is not applied:
rewrite 2: type must be protocol, rewrite_host, …"). The pipeline still saves with the step as it is, but changing the
step means fixing or removing the entry, since a changed step is checked
in full. Each execution records them under the step as
`skipped_entries`, shown with their reasons in the Pipeline Executions
window and on the **Executions** tab; an expanded exchange says how
many entries were not applied, and **All steps** opens the list.

### Saving

**Save** validates the pipeline (a duplicate name, a condition without a
type, a step its plugin refuses, a choice without a branch, a call to a
pipeline that does not exist) and shows a problem without saving: a
node's under that node (a branch's or catch's under its container),
anything else above the form. A save can also succeed with
**warnings**, for what is allowed but likely a mistake: a parameter no
step reads, a Call that omits a required parameter, an endpoint that
does not fill a required inner parameter of a wrapper around it, a
[Set](plugin-set.md) step with no values yet, which changes nothing.
**Save**
lists them in a "Saved with … warnings" box above the Save buttons until
the next save; a new pipeline's flow opens with them in its notice;
the MCP tools return them with the pipeline. The tenant's
[conventions](assistant.md#conventions) are checked on the same save:
a name, description, label or new step id that breaks a refusing rule
is shown under its field or node with the rule's message and example,
and a warning rule's message joins the warnings. A pipeline saved
before a rule keeps its name and step ids. A successful save clears
the tenant's pipeline cache. The MCP tool `validate_pipeline` and `POST
/tenants/:tenant_id/pipelines/validate` run the same checks without
saving. Drafts, closing and discarding are under [drafts and
saving](#drafts-and-saving).

### Connecting an exchange

The **Connected Exchange** box at the top of **Details** shows the
exchange the pipeline is connected to, with a copy button and, with the
[Workbench](workbench.md) on, **Show**, which opens
it as a Workbench tab; or **No exchange connected**. A **connected
exchange** is stored with the pipeline; a **linked exchange** is only
the one you opened the pipeline from, kept in the address while it is
open. The box works as the box in the
[test editor](tests.md#the-test-editor) does:

- Paste an id into **Paste Exchange ID** and press **Update** or Enter
  (Enter there does not save the pipeline). The id must name an exchange
  of this tenant that you can read; otherwise a notification says so and
  nothing changes.
- **Connect last match** connects the exchange the pipeline [last
  matched](#connected-exchange-and-last-match) in the last day. It is
  greyed out, with **No match in the last day** as its tooltip, when
  there is none; a new pipeline does not have it.
- **Clear** removes the connection and its copy, after a confirmation.
- **Opened from exchange …`<last 8 characters>` · Connect it** appears
  under the box when you opened the pipeline from an exchange that is
  not the connected one: through **Pipeline** or **View pipeline** on an
  execution or an exchange, or through a Call step or the nesting panel
  of another pipeline's editor (which pass on the exchange that editor
  previews). **Connect it** connects that exchange.

Each takes effect in the editor at once (the
[preview](#previewing-against-the-recorded-exchange) and the step
editors' suggestions follow) and is written when you save; leaving
without saving leaves the stored connection as it was.

#### The copy of the connected exchange

Whenever a pipeline is saved with a new connected exchange (from the
editor, the JSON:API or the MCP tools), it keeps a copy: the request and
response heads, the request as the client sent it when a pipeline
changed it, the bodies stored as text up to 64 KB each, every execution
recorded on it (with its steps' variables) and the outputs of the calls
its steps made. Clearing the connection removes the copy. Once
retention has removed the exchange or its executions, the preview, the
step editors' suggestions and a new Transform step's starting side use
the copy. A body over 64 KB, or stored as binary or in a file, is not in
the copy whole, so the preview reports it as skipped rather than run on
part of it. The copy holds values as recorded and is masked for you as
the exchange is. Pipelines connected before copies existed got one at
the upgrade if their exchange was still stored.

### Connected exchange and last match

A saved pipeline's expanded row in the
[list](app:/pipelines?pipelines_tab=pipelines) and the editor, under its
heading, show two lines:

- **Connected exchange · View exchange**, which opens it in a Workbench
  tab. Once retention has removed it: **Connected exchange no longer
  stored · preview uses the copy from <time>** (just the first part
  without a copy). No line without a connected exchange.
- **Last matched 12 min ago · View exchange**: the newest recorded
  execution of this pipeline in the last day, not counting a run of an
  Async step's own steps; hover the time for it in
  full. The line ends in **exchange no longer stored** when that exchange
  is gone, and reads **No match in the last day** when there is none. It
  is based on recorded
  [executions](app:/pipelines?pipelines_tab=executions), so traffic the
  tenant does not record does not count.

Both are read when the row expands or the editor opens. In the editor,
**Last matched** is the match the preview's **Last match** and **Connect
last match** use, kept while you edit. The refresh button after the line
looks it up again: the line, **Last match** and **Connect last match**
move to the newer match, and a preview on **Last match** runs again. A
new pipeline has no such button.

### Previewing against the recorded exchange

A pipeline with a connected exchange or a match in the last day shows
**Preview against the recorded exchange** in the **Preview** column,
with **View Exchange** (as a [Workbench](workbench.md#exchange-tabs)
tab), **Save as pipeline test**
([saving a test](pipeline-tests.md#saving-a-test)) and **Refresh**.

- **When it runs.** The preview runs the pipeline as it stands in the
  editor, saved or not, when the editor opens and after every change.
- **What it does.** It uses the code live traffic uses and sends,
  records and saves nothing, unless you
  [run a step](#running-a-step-that-reaches-outside). It runs the phases
  in traffic's order (request head, request body, response head,
  response body) and carries the exchange's
  [variables](#sources-targets-and-variables) from one to the next.
- **The exchange** is read once; **Refresh** reads it again.
- **What else uses it.** It also gives the step editors their
  suggestions (JSON paths, header and query names) and a new Rewrite or
  Transform step its starting side.
- **Who may run it.** Any member may preview a saved pipeline as it
  is. Previewing other steps (an edited, unsaved pipeline, or steps
  given to the MCP tool `preview_pipeline` or the API route
  `POST /tenants/:tenant_id/pipelines/preview`) needs the right to save
  the pipeline, or to create one when it is not saved: those steps run
  on the exchange as it was recorded, unmasked, and can read the
  tenant's stores.

**Preview against:** names the exchange and offers the others; only the
active one shows its time, the rest have it as a tooltip:

- **Connected exchange · <time>**: the [connected
  exchange](#connecting-an-exchange). Once it is no longer stored the
  preview runs on its [copy](#the-copy-of-the-connected-exchange) and
  this reads **Connected exchange · copy from <time>**. A saved pipeline
  with none shows **Connected exchange · none**, greyed out.
- **Linked exchange · <time>**: the exchange you opened the pipeline
  from, through **Pipeline**, **View pipeline** or **Show** on an
  execution or an exchange. Choosing it never changes the connection
  (**Connect it** does). It is not offered when it is the connected
  exchange; when it is not in this tenant or you cannot read it, the
  column says the exchange you opened the editor from is not available.
- **Last match · 12 min ago**: the exchange of the pipeline's newest
  recorded execution in the last day (**Last call** for a [private
  pipeline](#private-pipelines)). The refresh button after it looks
  again.

Which of them the preview runs against:

- **Where it starts.** On the linked exchange, else the connected one,
  else the last match. With none of them the column says how to get one
  (a new pipeline asks you to link an exchange, and previews against the
  exchange it was made from, if any).
- **The choice is kept in the address** (`preview=opened`,
  `preview=source` or `preview=last`, the linked exchange as
  `exchange=<id>`), so a reload keeps it; closing the editor drops it.
- **The last match** is looked up once and kept while you edit;
  **Refresh** with **Last match** selected, or the refresh button after
  **Last match** or in the heading, looks it up again.

The preview starts from the request as the client sent it. The monitor
records a request's method and headers as forwarded, and its URL and
`Host` as sent, with a Rewrite's target in **Forwarded To** and
**Forwarded Host** ([exchange detail](recording.md#exchange-detail));
when a pipeline changed the request, the exchange also keeps the
original, and the preview runs on that. So a pipeline that already
applied to the exchange, such as on its last match, shows its effect
once, not twice. An exchange recorded before this was kept starts from
the request as forwarded.

**Drafts of other pipelines.** Drafts are used for the preview only;
traffic, the Pipelines page and other browsers run what is saved.

- **A called pipeline.** A [Call](plugin-call.md) runs the called
  pipeline as saved, except while that pipeline is open with unsaved
  changes in the same browser tab's
  [Workbench](workbench.md): the preview then runs
  its draft and says **Calls the unsaved draft of «tax»**, and a change
  there reruns this preview about a second after you stop typing. Once
  the called pipeline's tab closes or is replaced in its pane, the saved
  version runs again.
  A [request's draft](#live-saved-and-drafts-for-requests) calls the
  request's other drafts, as last saved.
- **Calls nest.** When checkout calls cart and cart calls tax, with both
  open, checkout's preview runs both drafts; with only tax open, the
  saved cart calls tax's draft.
- **A wrapper** open with unsaved changes runs as its draft
  [on the way out](#on-the-way-out) and in its On error (**Runs the
  unsaved draft of «request context» around this one**). Which pipelines
  wrap this one still follows the recorded exchange, so a draft's host
  or conditions do not add or remove it.
- **A wrapper's own preview** does not run the pipelines inside it, so
  their drafts do not change it.

**Large bodies.** Against a body over 256 KB the preview runs in the
background: **Updating…** shows beside **Refresh**, the last result is
dimmed, and only your latest change is previewed; **Add step…** shows
**Adding step…**. For a JSON body that large, **Response body**'s diff
compares the first 4999 pretty-printed lines and says so.

**Sampling a large response.** When the response is over 64 KB, a
checkbox at the top of **Response body**, **The response is over 64 KB:
preview it on a sample**, is on until you turn it off:

- **What a sample is.** A JSON response with every array cut to its
  first 10 items at every depth, then, if still over 512 KB, cut to its
  first 512 KB as valid JSON. **Items kept of each array** and **then
  cut to at most (KB)** can be changed for the editor session.
- **What is never sampled.** A response that is not JSON, and a
  recording that kept only part of the body (no body step runs on that
  until **Call upstream now** gets it whole). Only the response is
  sampled.
- **How it shows.** A sampled body says so in an amber box with what was
  kept, its section's summary reads **on a sample**, and the bodies
  shown are marked **(sample)**: counts, totals and anything past the
  cut differ from live traffic, which always runs on the whole body.
- **Run on the full body** previews once on all of it; your next change
  samples again.
- **Generate from step input** and the JSON field suggestions use the
  sample.
- A body over the tenant's cap or the **Body limit** is judged on its
  whole size, as on traffic.

**What it shows.** **Match**, **Request**, **Directives**, **Request
steps**, **Response** and each body open and close from their title,
and your browser remembers what you closed. A closed section sums up
what the steps changed (`URL changed · 2 headers changed · body
changed`) and how many ended in each outcome (`2 applied`, `1 failed`).
Headers are listed one line per value; the copy button copies them as
the steps left them.

- **Match**: the host pattern and each condition with a tick or a cross,
  so a pipeline that does not match shows which condition fails. Body
  conditions see the recorded request body.
- **Request**: the method, URL and headers before and after the steps,
  each changed header marked added, removed, changed or set, its old
  value struck through. The steps run even when the pipeline does not
  match, so their effect shows while you write them.
- **Directives**: what Configuration steps would set, such as a timeout.
- **Request steps**: each step's outcome, time and reductions, as on an
  [execution](#step-outcomes).
- **Response**: the recorded status and headers before and after the
  response steps, or that the exchange has no response. When a step
  answers (a Respond, an Implementation of own steps, On error), or a
  step fails and nothing answers (the error answer the exchange would fail with),
  that answer replaces the upstream's response and no later response
  step runs, as on traffic. The banner above the sections says which
  step answered and with what.
- **Request body** and **Response body**: for a side a body step works
  on, a line diff of the body before and after, as the [staleness
  review](staleness.md#body-drift) shows it (JSON pretty-printed,
  removed lines red, added blue, three lines of context; a size and hash
  for a binary body), or **Unchanged**. **Show full bodies** opens both,
  and **Show raw diff** compares JSON or XML as sent.
  - **Limits.** These follow the tenant's
    [**Allow body transformations**](#body-transformations), its cap and
    the editor's **Body limit**, as traffic does: a body traffic would
    not hold
    ([when the body cannot be held](#when-the-body-cannot-be-held))
    reads **Not held** with the reason. With **Refuse** the body step
    fails with `body_too_large` or `body_unavailable` and the preview
    shows the 413 or 502 the client would get (or the On error answer
    that catches it); with **Bypass** the body steps are skipped.
  - **A body the recording does not have whole** (compressed, not
    stored, cut) says so and fails nothing.
  - **With a limit of 0** the preview runs body steps on bodies up to
    16 MiB and shows a larger one as not previewed, never as refused.
  - **An answer's body** shows in **Response body**, marked **answer**,
    whole and open, with the outcomes of the body steps that ran before
    a response-side answer under it.
  - **A body no step works on** is marked **no body step**, and **Show
    body** opens it.

Under a body the recording kept only in part, a note says how to get
all of it: **Call upstream now** for the preview at once; for the next
recording, add the host to the tenant's
[**Large payload file storage**](app:/tenants/{tenant}?tenants_tab=storage)
domains or, where [the Configuration plugin](#the-configuration-plugin)
is available, a Configuration step in Before with **Large bodies** set to
**Record in full to a file**, then send the request again.

**Masking.** Values are redacted and masked by the tenant's settings in
the query, headers, bodies and step summaries:

- A header or query parameter a step writes under a masked name is
  masked too, and a masked value a step replaced still shows as changed.
- The preview is masked for everyone, members who may see unmasked
  values (tenant admins and members granted it) included, and so are the
  Inputs, the hints in the step fields, the URLs of the executions and a
  test as the flow shows it. Such a member reveals a value with the eye
  where the exchange is shown (**View Exchange**).
- Redacted values stay redacted for everyone.

Members who may only read a pipeline can preview it and switch
exchanges. When retention removed the exchange and the pipeline has no
copy of it (the last match, or a connection changed and not yet saved),
the panel says it is no longer stored.

The MCP tool `preview_pipeline` and `POST
/tenants/:tenant_id/pipelines/preview` run the same preview against any
exchange you name, or the connected one (its copy once it is gone). They
take `inputs`, the [parameters](plugin-call.md#declared-parameters) a
caller passes, and `outer_values`, what pipelines inside a wrapper write
to its [inner parameters](#inner-parameters). For a saved nested
pipeline they run the pipelines outside it as the editor does and start
from what those set on the exchange; a value passed in `outer_values` or
`context_values` replaces the recorded one of the same name.

#### Running a step that reaches outside

A step that reaches outside the proxy, a [Request](plugin-request.md)
step today, is marked with a globe beside its plugin name on its card
and in the preview, and with ↗ in the step picker. The preview never
sends such a call on its own. When the previewed exchange went through
the pipeline on live traffic and the step made its call then, the
preview uses that call's recorded response, including inside a pipeline
a [Call](plugin-call.md) step or a script's `pipeline.call` runs. A
pipeline a script or a [For each](plugin-for_each.md) calls several
times takes each call's own response, in the order they were made; a
call the recording does not have takes the last one again. Otherwise the steps after it that
read what it wrote (`${var.response}`, a Transform, a Validate JSON, a
Respond) see nothing.

The step's card has a strip under its header, also when folded:

- **Run** sends that one call for real, with the inputs the preview has
  at that point (the request as earlier steps left it, and outputs of
  earlier steps you ran): as the step's client, through the forward
  side and its pipelines, with its retries and redirects, recorded as an
  exchange whose parent is the previewed one. Every other step still
  runs dry. Once there is an output it reads **Run again**.
- **Use the recorded call**, when the previewed exchange recorded the
  call (also a call made inside a pipeline the exchange reached through a
  Call step or a script's `pipeline.call`, when opened from that step),
  keeps that response without sending anything.
- **Forget** drops the kept output.

What the step wrote is kept on the pipeline and used by every later
preview in place of the dry run, with its [outputs](#step-outputs): a
Script after a Request with no To row reads `steps["id"].body` as on
traffic. A response body cut at 64 KB or not text gives no `body`
output, and the row says so. It is kept as the [recording](recording.md)
would store it: values under names the tenant redacts, and body parts its
body patterns match, are kept as the redaction marker. Kept outputs are
stored with the pipeline in the database, and so are in its backups. A
badge on the card and the preview row says what the preview uses:

- **Dry run · writes nothing**: nothing kept; the step only says what
  it would call. When its To rows would have made the response of an
  [implementation of its own](#an-implementation-of-its-own), the
  preview goes on with the recorded response, marked **recorded**.
- **Using output of a run**: the last **Run**.
- **Using recorded call**: the recorded call, kept or, with nothing
  kept, the one on the previewed exchange.
- **… · stale**, in amber: the output came from a different call than
  the step makes now; it is still used.
- **Output too large to keep**: the step wrote a value over 64 KB, which
  is not kept.

A row using a kept output has a blue edge in the preview (amber when
stale). Under the badge: the call's status, **ran** or **from live
traffic**, **View exchange**, and **The call as saved**: the request as
the step built it and the response as it came (bodies cut at 64 KB,
each with **Find in body**), masked as the exchange is. Headers a forward-side pipeline added show
only if the service echoes them.

An output belongs to the call that made it: method, URL, headers, body
and client. When the step, or an earlier step, changes any of them,
the output is stale and the card says what changed ("The step now calls
GET …?v=2; this output came from GET …").

**Run**, **Use the recorded call** and **Forget** need the right to edit
the pipeline and a saved pipeline to keep the output on (the step itself
may be unsaved). Read-only members see the badges and outputs. Outputs
are not part of the pipeline's definition, its versions or an export.

#### The upstream call

The **Implementation** says where the response comes from. While it is
empty its picker offers, under **Where the response comes from**:

- **Continue**: the inner pipelines, then the upstream (or the proxy's
  404 on a site with no upstream), with the request as Before leaves it;
- **Upstream**: the site's upstream, now; not offered when the host
  reaches only a site with no upstream;

then the other plugins and containers, for a pipeline that makes the
response itself ([an implementation of its
own](#an-implementation-of-its-own)).

- Once the section holds own steps it no longer offers Continue or
  Upstream; once it holds one of those, it has no picker. To swap,
  delete the card and add again.
- An empty Implementation warns that nothing makes the response yet, and
  so do own steps of which none can make one, since the proxy then fails
  the request with `no_response`.
- To catch the failures of Continue or Upstream, add a **Try** to the
  empty Implementation first: its empty steps offer them.

A **Continue** card shows **Inner pipelines, then the upstream** with
"After runs on what comes back". The editor cannot run that chain: the
card shows the response the exchange came back with, which After runs
on, and is never marked stale, since the chain's final request always
differs from this pipeline's.

An **Upstream** card holds the call, with **Call upstream now** and
**Use the recording again**; the preview shows the same node between
request and response. One sentence says what the response side runs on:

- **The steps below run on the recorded response**, with its status,
  when it was recorded and **View exchange**. When the upstream did not
  send it, the line says who did: the proxy (an error answer, a mock, a
  refusal), a pipeline's answer, or the response cache. When the
  recording kept only part of its body, an amber box says how much, that
  no body step runs on it, and how to record it whole, with its own
  **Call upstream now**. The card's **What came back** shows the body
  before After; when the upstream answered with an empty body it says
  so, as does the response's body section, and a body the recording did
  not keep is named with the reason.
- **The steps below run on the response from your call**, with its
  status and when you called.
- **No upstream call: a step answered locally**: a Respond step, or On
  error, answered; traffic would not call the upstream either.
- **No upstream call: the Implementation's own steps make the
  response**.
- **A step would make this response; a dry run calls nothing, so the
  steps below run on the recorded response**.
- **This site has no upstream: live traffic gets the proxy's 404 Not
  Found, and After does not run.**: a [reverse site with no
  upstream](reverse-proxy.md#a-site-with-no-upstream) that no step
  answered or moved to another host; the call reads **no upstream** and
  the response shown is that 404.
- **…, but the request has changed**, in an amber box: the request the
  pipeline sends now differs (method, URL, headers or body, named) from
  the one that got the response. The proxy's own headers (`Host`,
  `Content-Length`, `Connection` and the other hop-by-hop ones) and the
  scheme's default port are not compared.

**Call upstream now** sends the request as the request side leaves it
to the upstream once; every later preview's response side runs on that
answer. **Call again** sends it anew; **Use the recording again** goes
back to the recording.

- **How the call is made.** It goes straight to the upstream, as
  **Direct to upstream** in [Replay](replay.md) does: the
  internal-address checks and the tenant's TLS verification apply, but
  no pipeline runs on it and it is not recorded, so **The call as
  saved** is its only copy (the first 64 KB, or just the size for a body
  kept in a file).
- **How long it waits.** As long as a
  [Configuration](#the-configuration-plugin) step's timeout allows, else
  10 seconds.
- **Writes ask first.** A `POST`, `PUT`, `PATCH` or `DELETE` asks first,
  since it repeats a write.
- **The body kept.** The body is kept whole up to 16 MiB; over 64 KB it
  lives in a file in the body storage directory (beside the tenant's
  mock bodies), removed when you call again with a smaller answer, use
  the recording again or delete the pipeline. A larger body is kept cut
  at 64 KB and reported as not previewed.
- **Compressed answers.** A `gzip`, `deflate` (zlib-wrapped or raw),
  `br` or `zstd` answer is decoded for the steps and **Show body**, as
  traffic decodes it, with the upstream's `Content-Encoding` still
  shown; another coding, several, or one that does not decode is
  reported as not previewed.
- **An unsaved pipeline.** It works on an unsaved pipeline too (one you
  are creating from an exchange): **Save** keeps the answer, closing
  without creating it drops it.

Only a forward-proxy exchange can call its upstream from the preview: a
reverse-proxy exchange's upstream is the one its [site](reverse-proxy.md)
names, so its **Call upstream now** is greyed out. The rights are those
for running a step, and the answer is kept with the step outputs,
outside versions and exports.

The MCP tools `run_pipeline_step`, `forget_pipeline_step_output` and
`use_recorded_pipeline_call`, and `POST
/tenants/:tenant_id/pipelines/run-step`, `forget-step-output` and
`use-recorded-call`, do the same; `step_id` `__upstream__` stands for
the upstream call. `preview_pipeline` and the preview route use the kept
outputs, a step outcome's `saved_output` carries their state (`stale?`,
`changed`, `call_then`, `call_now`), and the preview's `upstream`
describes the node.

### Inputs from other pipelines

The preview runs this pipeline alone, but a nested pipeline reads what
the others set: the outer pipelines' Before steps run first (a request
id, a time stamp), and the pipelines inside its Continue run before its
After. Those values were recorded on the previewed exchange, and the
preview runs with them. **Inputs from other pipelines**, at the top of
the preview, lists them:

- **At the start**: what the outer pipelines had set when this one
  began.
- **From the inner pipelines**: what the pipelines inside its Continue
  added or changed, put in before After runs (so a change to this
  pipeline's Before still shows), with what they wrote to [inner
  parameters](#inner-parameters) as `outer.<name>`. Left out when an
  Upstream, or an answer before the Continue, keeps the request from
  reaching them.
- **Parameters**, for a pipeline another calls: a field per [declared
  parameter](plugin-call.md#declared-parameters) (or per input its steps
  read, when it declares none), started from a recorded call's value,
  else the default. With **Run as a call** on (the default when it
  declares parameters) the preview runs it as a Call does: defaults
  fill empty fields, values convert to their types, a missing required
  one or a failed conversion stops the run with `input_error`, and the
  response is what the caller gets (the [Return](plugin-return.md)
  value, else the last producing step's output). An empty field passes
  nothing; a recorded value cut short or redacted is marked and not
  used. Without declarations every field passes text, while a script's
  `pipeline.call` may pass a number: declare the parameter's type to
  preview it faithfully.
- **Context**: the [context](#context) the pipelines around this one
  would have written.

Each value names the pipeline that set it (**set by**), and the heading
counts values and pipelines. Like [Outputs](#outputs), the box holds
**Values** and, when pipelines ran outside this one, **On the way in**:
one folded row per pipeline, outermost first, with its request-side
steps as they ran then, and **Edit**, which opens its flow. Both collapse and stay
as you left them. The values come from the exchange's [pipeline
executions](recording.md#the-pipeline-executions), where each step that
writes a variable records them, and a Call step records what it passed.
On an exchange this pipeline did not run on, it is placed among the
others by priority.

Type over a value to try another: text as it is, anything else as JSON
(text that is not JSON is marked, and the recorded value runs). Changes
last for this preview only; **Reset to the recorded values** drops them.
A value masked for you runs as recorded and cannot be typed over.

### Outputs

**Outputs to other pipelines**, at the bottom of the preview, is the
other end: what this pipeline hands on, and what the pipelines around it
make of it [on the way out](#on-the-way-out). Its **Values** are what
the exchange ends with once this pipeline and the outer pipelines' way
out have run: **Inner parameters** (`outer.<name>`, read by the wrapper
after its Continue) and **Variables** (what later pipelines start with).
A row this pipeline set or changed is marked **set here**. Values are
masked as a step's variables are; JSON or XML is formatted in a box with
a copy button.

Beside each value, **Recorded** is what the exchange ended with when it
went through. A value that differs, or exists on one side only, is
marked **differs**, so a draft change that alters what the wrapper or
later pipelines get shows there. A recorded value cut short or redacted
is named and not compared.

### On the way out

A nested pipeline does not have the last word: on the way back, the
pipelines outside it run their response side on its response. **On the
way out**, in the Outputs box, runs them as saved, innermost first, as
traffic does: an answer this pipeline gives goes through their After
too, a failure looks for a catch and On error in them, and a wrapper
checks its parameters at its Continue. Their body steps get the body as
traffic would ([when the body cannot be
held](#when-the-body-cannot-be-held)): one set to **Refuse** fails with
`body_too_large` or `body_unavailable` and **What the client gets** shows
the 502 or its On error answer; one set to **Bypass** lists its body
steps skipped. Each pipeline is a folded row (its name, how its steps
ended), unfolding to the steps and **Edit**, which opens its flow; their steps that
reach outside run dry. **What the client gets** compares this
pipeline's response with the one leaving the last of them: status,
headers and body.

They are the pipelines that ran outside this one on the exchange, placed
by priority; one disabled since is left out. Each runs with its own
variables as its request side left them, so a wrapper's After reads
what its Before wrote. A preview run as a call has no way out.

An error no try caught goes to [On error](#on-error) as on traffic:
this pipeline's own first, then the wrappers', inner to outer.
**On error of the pipelines outside** lists what each did, and the
answer names the one that answered; only the pipelines outside that one
then run their response side.

## The flow view

The flow view draws a pipeline as a diagram, previews it on an exchange,
runs its tests and edits it. **Pipeline** opens it as a Workbench tab:
in a pipeline's row on the [**Pipelines**](app:/pipelines) list (the
table's actions menu, the tree row's icon, **View pipeline** in an
expanded row), on each pipeline of an exchange's executions and on a
Call step's called pipeline there (previewing that exchange), and from
**View pipeline** in the Pipeline Executions window. An exchange's
**Pipelines** badge, and **Show** beside its pipelines' time, open the
innermost pipeline that still exists. It shows the saved pipeline, or your draft while you have
one open. Every member can open it; a member who may write pipelines can
change it there. It is also a page of its own at `/pipelines/<id>/flow`.

The request comes in on the left and the response leaves on the right:
**Before**, **Implementation** and **After** as dashed areas with their
steps joined by arrows, and **On error** below, since it runs only on a
failure. Each step shows its plugin, step id and a one-line summary; a
Call step links to the called pipeline's flow. The step the response
comes from (Continue or Upstream, or the try or cache around it) has a
blue border. A disabled step, or one whose plugin is not installed or
licensed, is dashed and faded, with a note saying why. A [private
pipeline](#private-pipelines) is drawn as a call.

A choice, a try and a cache are boxes with a lane per list: a choice one
per branch (labelled with its description or When), then
**Otherwise**; a try its body, then a lane per catch; a cache the steps
it runs on a miss. Hover a lane label for a long condition in full.

Each step shows the
[context](#context) it uses as chips: `→ request_id` written,
`← request_id` read (three, then a count; hover for words and the rest).
A Call step, and a choice, try or cache on its heading, show what they
read; a Script that uses the whole `context` table shows `← context`.
The chips follow your draft. While the preview has a result, a step that
ran shows values too (`→ request_id = 7f3a…`, cut to one line, masked as
everywhere); a step that did not run, and the wrappers, which the
preview does not run, show names only.

Click a step or a container's heading to open its details beside the
diagram: section, description, summary, called pipeline, error policy,
timeout, a choice's branches with their whole When.

### The Summary

The left menu has the pipeline's **Summary** under its sections; in a
Workbench tab it stands left of the diagram, and a click on **Summary**
folds it. While the menu is a strip of icons, its **Summary** button opens
it over the page. It is not shown in Parallel and Text.

- **Settings** says whether the pipeline is **Enabled**, its priority,
  deadline, connected exchange and labels, and the **Parameters** and
  **Context** it declares (three names and a count; hover for all). Click
  it for all the settings: also description, body limit, over-the-limit
  policy, failure logging and body index. From Tests and Alerts it takes
  you to Configuration.
- **Wrapped by**, **Called by** and **Calls** list the pipelines around
  this one, each a link to its flow, and say which are on the canvas.
- **Triggers** lists the triggers that run it, **API** the API definitions
  that cover its host and path, and **Possible responses** the statuses it
  can answer with.

It follows the draft, so it says what a save would.

### Editing in the flow

[**New Pipeline**](app:/pipelines/new/flow) on the
[**Pipelines**](app:/pipelines) list starts a new pipeline in the flow
(a Workbench tab, or `/pipelines/new/flow`): a blank one, its
Implementation empty until you pick **Continue**, **Upstream** or own
steps there (an enabled pipeline is not created before something there
makes the response; a disabled one may be), in its own draft, in the layout you last
picked or your default. All four layouts share the draft. Give it a
name and a host (**Settings** in the Summary and **Match** on the
canvas; the line at the foot names what is missing) and add steps.
**Create** saves it in any layout, and the flow becomes the new
pipeline's. When someone else in the draft creates it, your flow follows
and says who did; when they discard it, the flow closes. A new pipeline
has no **Tests**, **Alerts**, **Executions**, **History**, wrappers or last match.

Between **Request** and **Before**, a
**Match** box shows the host and conditions on one line; click it for
the list.

**Configuration** is always in edit mode for a member who may write
pipelines. **Save** and **Discard** stand in the bar at the flow's foot
and turn on with unsaved changes. Changes go into the pipeline's draft,
the one the editor works on, so each shows the other's changes as they
are made. The line at the foot names the saved revision, when it was
saved and by whom (shown without edit mode too), counts the unsaved
changes and names what would stop a save. When the exchange the preview
runs against went through another revision than the saved one, a note
above the diagram says which: steps that differ from the revision it went
through have no recorded calls on it, so the preview may answer
otherwise than the exchange did. **Discard** drops them for everyone in the
draft. Another tab leaves edit mode and keeps the draft. A link from an
exchange or execution opens **Executions** with that execution picked.

Closing the Workbench tab with unsaved changes asks first: **Keep
editing**, **Discard and close**, **Close and keep the draft** or **Save
and close** (a new pipeline: the first two). On the flow page the
browser asks before you leave.

With a step picked on **Configuration**, the right panel has two tabs,
**Pipeline** (the pipeline's settings, as a click on **Settings** in the
Summary shows them) and the step's details.

In edit mode:

- The pipeline's settings are fields, as in the editor's **Details**:
  the **Connected exchange** (**Show**, paste an id and **Update**,
  **Connect last match**, **Clear**, **Connect it**; it goes into the
  draft and the **Preview** menu's **Connected exchange** follows),
  labels (with the **Suggested:** `path` label for a new pipeline),
  **Parameters** and **Context** (add, change, remove, **Declare from the
  steps**). The **Match** box holds the **Host** (**Any host** or
  **Specific hosts**) and the conditions (**Add condition...**, edit in
  place, bin).
- A step's details hold its plugin's form; a JSON path field offers the
  preview body's paths, and hovering a field that holds a template
  (`${steps.find.body.id}`, `{{NAME}}`) shows what it gives on the
  preview exchange at that step, masked as the preview is, or why it
  does not resolve (in Executions' **As recorded**, on a dry run of the
  recorded request). A template you just typed shows its value once the
  preview has run again. **Id** and **Description** are fields too, and
  apply as you type, so **Save** turns on with the first change; an id
  the draft refuses (one another step has, or one with a `.`, a space or
  another character a [step id](#step-ids) cannot hold) stays in the
  field, marked, with the reason under it, and **Save** waits until you
  correct it, since the step still has its earlier id.
  **Policy** holds **On failure** (**on failure: fail** or **on failure:
  go on**, as in the [editor](#steps)) and **Timeout (ms)**, empty for
  the default; a timeout that is not a whole number over 0 is refused in
  the same way. The **Enabled**
  switch beside the step's section turns a step, or a container with all
  it holds, off and on; the step the response comes from has none.
- A container's details hold its settings: a **Choice**'s branches
  (**Id**, **Description**, **When**, a bin except on the last, **Add
  branch**, **Add Otherwise** / **Remove Otherwise**); a **Try**'s
  catches (**Errors**, comma-separated, empty for any; **Then**, go on
  or propagate; **When**; a bin except on the last; **Add catch**); a
  **Cache**'s **Key**, **Store**, **TTL**, **Wait** and limits, **Skip
  the lookup when**, **Keep only when** and, around the Upstream, the
  response rules (statuses kept and three yes/no rules).
- The diagram shows a **+** wherever a step can go, in every section and
  lane. Click it to pick a plugin for that side (a filter narrows them)
  or a Choice, Try or Cache; the new step opens in the details. Drag a
  step, or a container by its heading, onto a **+** to move it (Escape,
  or dropping elsewhere, cancels); the details also offer **Move
  earlier**, **Move later** and **Remove**. The step the response comes
  from (**Continue** or **Upstream**) does not move, but its details
  offer **Remove**; an Upstream inside a response cache goes with the
  cache. The **+** in the emptied Implementation (or in the Try around
  it) then offers **Continue** and **Upstream** under **Response
  source**, as the editor does, or the pipeline's own steps; an empty
  Cache offers Upstream alone. A choice runs its first
  branch that holds, so branch order matters: drag a branch label onto
  another branch of the same choice, or use its arrows. **Otherwise**
  always comes last.
- The line at the foot names what to fix before saving. When a
  save is refused, each step the refusal names gets an orange border and
  a **Fix to save** pill (the messages are in its tooltip) until it is
  fixed or the draft discarded; its details show each message where it
  belongs: under **Id**, **Description**, **On failure** or **Timeout
  (ms)**, at the From or To row it is about, or in a red box at the top
  of **Configuration** (a container's, at the top of its details). A
  message from the pipeline-wide checks that names what a To writes
  (an inner parameter written too late, say) also outlines that To's
  fields in red, the message in their tooltip.

The Continue or Upstream step stays where it is and takes nothing beside
it: change it in the editor. Wrappers and called pipelines are edited in
their own flows. A flow at an earlier revision, of a deleted pipeline,
or for a member who may not write pipelines is read-only.

### A pipeline as it ran

A pipeline has a **revision**: 1 when created, plus one for every save
that changes it (**Save** in the editor, the Enabled/Disabled toggle, an
import, a version restore, a save through the MCP tools or the
JSON:API). Every exchange records the revision of each pipeline that ran
on it, called ones included, and every execution its pipeline's.

**Show** beside a pipeline deleted since, in an [expanded
exchange](recording.md), opens the flow at the revision that ran. A note
says which revision and when it was saved, and links to the pipeline as
it is now. That flow is read-only: no changes, no draft, no redraw on a
save. Its wrappers and called pipelines are drawn at the revisions the
exchange recorded for them, the others as they are now; Configuration
previews that revision on the exchange. A deleted pipeline is drawn from
its versions and marked as deleted. A pipeline that exists keeps every
version. A deleted one keeps its versions until the tenant's
[retention](storage-and-retention.md) has dropped the exchanges and
executions that could show it, and for as long as a release holds it or
a compiled version in use was compiled with it; a
revision no version holds draws the pipeline as it is now, with a note. A deleted pipeline on an exchange recorded before
revisions existed has no **Show**.

### Configuration

**Configuration**, **Tests**, **Alerts**, **Executions** and **History**
are the flow's tabs (Alerts: the pipeline's alerts and the rules about
it, see [Alerts on a pipeline](alerts.md#alerts-on-a-pipeline)).
Configuration shows the steps and, at once, what they did
on an exchange: a dry run as the editor's preview does, of your draft
when you have one open in the editor (rerun as it changes), else the
saved pipeline. Steps that reach outside use what they recorded, the
upstream's response is the recorded one, and wrappers show what they
recorded.

Under the diagram a strip shows what the preview gave: the status and
response time, how many steps changed the exchange, each step that ran
with its outcome and time, and **What the client gets** (for a private
pipeline, **What the caller gets**) with the body. Click a row to pick
that step on the diagram. The arrow at the strip's right end folds it to
its first row, which the browser remembers. Parallel and Text show the
preview in a column of its own instead.

The **Preview** menu at the start of the strip names the exchange in use
and picks another:

- It offers **Connected exchange** (or *none*), **Linked exchange** (the
  one you opened the flow from: an exchange or one of its executions)
  and **Last match** in the day.
- It starts on the linked exchange, else the connected one, else the
  last match.
- **Look up the last match again** looks for a newer match, and a
  preview on **Last match** moves to it.
- The pipeline's settings show the last match, or **No match in the
  last day**, with a button that looks again.
- With no exchange, the **Request** end says how to get one.

The diagram marks each step with what it did (**applied**,
**responded**, **failed**, …; a choice **branch 1**, **otherwise** or
**no branch held**) and fades the steps that did not run. The Upstream
or Continue step is never run by a dry run and never fades: **Response**
shows what came back. A called pipeline drawn inside its Call step shows
what the Call ran; opened on its own from the Call step's link (which
carries the exchange, as a wrapper's name does), it is dry-run as that
call runs it, with the inputs the recorded Call passed (as **Run as a
call**).

A step's details show its form (locked outside edit mode), its outcome
per phase with time and reductions, the calls it used, its outputs,
masked as everywhere, and **Open exchange**.

- **What it changed** shows the head's method, URL, status and headers
  before and after, a body's line diff (full bodies behind **Show**), or
  the answer it gave; a step that changed nothing says so.
- **The Upstream or Continue step** shows the upstream call instead:
  what was sent (method, URL, headers, body) and the body that came back
  before After.
- **A step of another pipeline** (a wrapper's, a called one's) shows
  what the exchange recorded.
- **On this exchange**, under a step's form, sums up the run: the
  exchange, outcome per phase with time and reductions, its error, what
  it changed.

The preview reruns a moment after every draft change, here or in the
editor; while a newer run is coming the last result stays, dimmed, with
**Updating…**.

With **Inline diff** on (the default; under **Show** in the toolbar),
the selected step has a card under it on the diagram (beside it in the
vertical layout) with what it changed: body lines (up to 40, and how
many more), headers set or removed, the answer, or its error. Drag the
card's corner to set its largest size, which the browser remembers; it
scrolls inside without moving the diagram.

The boxes carry times:

- **Steps that ran** show their time in microseconds, all phases summed.
  Steps that call out also show, in purple, the outside time the
  exchange recorded (the Upstream step the response time, a Request step
  its calls, every attempt and redirect).
- **Request**, the first box, shows the client's method, with who sent
  it (the client, else the client's address) and how long ago.
- **Response**, the last, shows the status the client gets (the dry
  run's, else the recorded one) with the exchange's response time and
  this pipeline's dry-run time.
- **Timing** ends their details, the Upstream step's and a Request
  step's: the dry-run time and every time the exchange recorded, from
  the request body's arrival and the pipelines' matching, request and
  response phases to the **time to first byte** (when the proxy had the
  response head) and the response time.
- **Match** says **matched** or **not matched** and how long matching
  took, and lists under **On this exchange** which host pattern and
  conditions held.

A step that reaches outside (a Request or Call step) shows the editor's
call strip in its details: whether a kept output is used, **Run** (**Run
again**), **Use the recorded call** and **Forget**; the Upstream step
**Call upstream now** (**Call again**) and **Use the recording again**.
They need a saved pipeline you may change and an exchange still stored
(not a copy), but not edit mode. Such a step also has a play button in
its node's top right corner on the canvas: the same **Run** (**Run
again**), or for the Upstream step **Call upstream now** (**Call
again**), without opening the step.

A Script step added in the flow starts from its input: once the dry run
reaches it, its default script is replaced by what **Generate from**
would build. **Generate from** works as in the editor.

**Request** and **Response**, the ends of the flow, show what the
exchange received and sent, as the monitor does.

The **Request** end:

- **What goes into the pipeline.** **Request** first lists what goes
  **into the pipeline**, as the editor's
  [inputs box](#inputs-from-other-pipelines): the **parameters** (with
  their source, and **Run as a call**), the **context** the wrappers
  would write and the **variables** it begins with. Change them as in
  the editor (**Add** or remove context rows; **Reset to the recorded
  values**); the changes are for the preview only and go when you switch
  exchange (connecting the current one keeps them).
- **Editing the request.** **Inputs**, beside the **Preview** menu, opens the
  **Request** end whatever is selected, with the request itself editable: method,
  URL, headers, body (**Find in body** on its label's line marks every
  match). A value left as shown keeps the recorded one. Nothing is sent
  and the response stays the recorded one.
- **Masked values.** The URL and the body show what the tenant masks as
  the mask, for everyone. A header the tenant masks shows as the mask
  and runs as recorded: a member who may see it unmasked reveals it with
  the eye (and hides it again), anyone else types a value over it with
  the pencil. A body too large or not text runs as recorded and says so.
- **Undoing.** While anything differs, **Inputs** and the **Request**
  end say *edited*, and **Back to recorded** undoes it all.

The **Response** end:

- **The status the client gets**: after the pipelines around this one
  ran their way out, so a wrapper that fails there (an inner parameter
  this pipeline left unfilled) shows its error status and **failed on
  the way out**, with the reason on hover.
- **What comes out of the pipeline.** **Response** first lists what the
  dry run wrote **out of the pipeline** (its variables); its **What the
  pipeline changed** has the editor's sampling of a large body and **Run
  on the full body**. Both follow the draft as you edit.
- **Recorded response**, below them, folded, is what came back when the
  exchange went through; no edit changes it, so open it to compare.

What the last action said (**Saved.**, **Connected.**) stands on the
**Editing** line as an **Info**, a save the checks warned about as a
**Warning**; an error keeps a row of its own.

A Call step that passed inputs lists them on its box: **Inputs**, then
`name = value` (six, then a count; long values cut; hover for all),
masked as in its details. A For each step lists the inputs its
iterations share and how many items it ran over (`12 items`); a Call run
by a For each shows the last recorded iteration's. A Script that used
`pipeline.call` shows how many calls it made (`3 calls`) and its last
call's values, with `last:` naming the pipeline when it called several;
a loop adds up its iterations, a call refused before its pipeline ran is
not counted, and a failed Script shows none. Tests and History draw none
of this.

### Live, saved and drafts for requests

A [request](requests.md) can hold a draft of a pipeline: a whole copy to
change and test before anything goes live. While an open request holds
one, a switcher stands beside the pipeline's name on the flow page, and
first in the flow's top row in a Workbench tab. It names the version you
look at and opens the others:

- **Live** is what traffic gets: the pipeline as it is saved, or with
  [release control](#releases) on, the released version, read only when a
  later one is saved.
- **Saved, not released**, with release control on, is the pipeline as it
  is saved when that is not what is live.
- **Draft of** and a request's title is that request's draft, with the
  version it was taken from and how many versions it is behind.

There is no switcher when there is only Live. Opening a pipeline from a
request that holds a draft of it opens the draft. Each one has an address
of its own, and in the Workbench a tab of its own, so you can put the
draft beside the pipeline.

You change a request's draft as you change a pipeline, in every layout,
alone or with others. **Save** writes the draft and says "Saved to the
draft of …. Nothing is live." The line at the foot names the
request, the version the draft was taken from, how far behind it is and
who saved it last. A draft has **Configuration**, **Executions**,
**Tests**, **Alerts**, where you change the [alert rules that go live with
it](alerts.md#rules-in-a-requests-draft), and **History**, which shows
[what the draft changes](work.md#pipeline-drafts). Left out are its triggers, its API section, running a step for real, and changing
another pipeline from here, since those act on live pipelines at once.

There are two ways to try a draft on a request. **Executions** lists the
live pipeline's executions: click one to run the draft on that request as
a preview, with nothing sent. **Send request** sends a real one, through
the draft as last saved: the systems it calls are called. **Run** in that
window picks the draft, the live pipeline or an environment, so you can
send the same request through each
([Replay](replay.md#replaying-from-a-pipeline)). An Async step's
background run runs the drafts too. A draft has caches and stores of its own:
it reads nothing that live traffic stored, live traffic reads nothing of the
draft's, and what a draft stored is gone within about an hour.
The preview runs the draft, and the request's other drafts where it calls
those pipelines or they wrap it, as last saved; pipelines without a draft
run as they are saved. Its [tests](#tests-in-a-requests-draft)
run on all of the request's drafts.

On a [private](#private-pipelines) pipeline's draft, **Send through** opens
the calling pipeline's Send request with this request's drafts picked under
**Run**, not the live pipelines.

**Make it live**, beside Save, puts the draft into the pipeline; with
release control on it is **Save into the pipeline**, and the next release
makes it live. It is there when the draft has no unsaved changes. While
the draft is behind the pipeline, the button is **Bring up to date**, which
brings the pipeline's changes into the draft first. Anyone who has the draft open is taken to the
pipeline; in the Workbench the draft's tab closes. If they have unsaved
changes in one of its tests, the test stays open as the pipeline's, with
the changes. Drafts are started on the request, and can be brought up to
date, put into the pipeline or discarded there too
([Pipeline drafts](work.md#pipeline-drafts)).
If the draft you have open is discarded there, you go to the pipeline
instead, or its Workbench tab closes. The draft of a declined request can
be opened and its tests run, but neither can be changed.

### Executions in the flow

**Executions** lists the pipeline's executions in a time range, newest
first, 20 to a page: time, method and path, status, duration and
revision.

- **The range** is the monitor's control (**Today** by default, **‹ ›**,
  **Custom**), kept with the page in the address. **Refresh** reads the
  list again in the same window.
- **One execution is always picked**: the exchange you came from, else
  the newest.
- **Pinned rows.** An exchange you came from outside the range is pinned
  on top, marked **Opened**, as is a connected exchange that is older or
  no longer stored, marked **Connected**.
- **Picking one** shows it on the diagram, and the preview stays on its
  exchange in **Configuration**, where the **Preview** menu names it
  **Selected execution**. Nothing is stored by picking.
- **With a step selected**, the right panel has two tabs, **Execution**
  and the step's details.
- **A link to another pipeline's flow** from here (a caller, a called
  pipeline, a wrapper) opens that pipeline's **Executions** on the same
  exchange; from the other tabs it opens its **Configuration**.

The bar over the diagram has a toggle, **As recorded** or **Preview**,
and a line saying what is drawn:

- **As recorded** (the default): the pipeline at the revision that
  execution ran on, read-only, with what was recorded and nothing run
  again. The line reads **As recorded · rev 4 · ‹time›**.
  - **What is the recording's.** Each step's outcome and time, a
    response cache's hit or miss and whether its Close stored the
    response, the wrappers and the called pipelines. A step's box lists
    the values it wrote, and its details show its recorded entry.
  - **Match** says the request matched (an execution keeps no
    condition's result) and how long the proxy took to find this
    pipeline, the pipelines it tried before it included.
  - **Response** shows the status the client got.
  - **Inputs** is off and the response cache switches are hidden: nothing
    drawn runs again.
  - **Templates.** Hovering a field that holds a template in a selected
    step's details shows what it gives on a dry run of the recorded
    request, which the tooltip says: a template that reads what an
    earlier step gave can differ from what the exchange got when it went
    through.
  - **A draft's run** is marked **Draft** in place of a revision, and is
    laid over the pipeline as it is now, with a note that says so.
  - **An execution without its revision**, recorded before revisions
    were kept, or at a revision no version holds any more, is laid over
    the pipeline as it is now, with a note naming the recorded steps it
    has no place for.
  - **A skipped Upstream.** When a step in **Before** answered (a
    response cache hit, a Throttle or Circuit breaker skipping to
    After), or the cache around **Upstream** hit, **Upstream** is
    **skipped**, with the reason: *the cache answered* for a hit,
    *Before answered* for a Throttle or Circuit breaker. Its outputs are
    the answer, which **After** reads as it would the upstream's.
  - **An Upstream that ran** shows, in its details, the body it sent,
    before any step changed it.
  - **A Response cache that hit** shows the answer it gave: its status,
    headers and body, before any step after it changed them
    (**Response** has what the client got too). An older hit recorded
    over HTTP/1.1 may show there the body After made of it, which was
    recorded in its place.
- **Preview** runs the exchange through a revision you pick in
  **Preview against**: your draft (when you have one open), the current
  revision, or an earlier one (newest first; the one the execution ran
  on says **recorded**). It is a dry run, as in **Configuration**:
  nothing is sent or stored, response caches are read unless you switch
  on **Ignore cached entries**, and **Inputs** is on. The line reads
  **Preview · rev 5 · on the exchange of ‹time›**. Wrappers are not run
  by a preview: drawn around it, each is marked **recorded**.

A **Response cache** step's details end with **In the cache now**: the
entry its store holds under the key this execution looked up, with its
age, size, status, headers and body, read again with the arrows. It is
the entry as it is now, not the one the exchange got: it may have
expired or been replaced since, and the cache keeps no link to the
exchanges it served. Entries are kept on each proxy instance, so this is
the one the instance serving the page holds. Looking at it counts no
hit or miss in the store's counters on the [**Stores**](app:/pipelines?pipelines_tab=stores)
tab and does not keep the entry from being evicted.

**As recorded** or **Preview**, and the revision a preview runs
through, stay in the address (`execution_preview`) and hold for every
execution you pick, also after you leave the tab and come back, so a
reload or a link shows the same view. A preview of your draft becomes a
preview of the current revision once the draft has no unsaved changes.
Your draft is never drawn or changed
by **As recorded**, and leaving the tab draws the flow as you opened it.

**Connect pipeline to this exchange**, in the right panel, stores the
connection at once (no save, no new revision) with a [copy of the
exchange](#the-copy-of-the-connected-exchange); with a draft open it
goes into the draft and **Save** writes it. Only members who may write
pipelines have it. A new pipeline, or one at an earlier revision, has no
Executions.

**Save as test**, in the same panel, saves a [pipeline
test](pipeline-tests.md#saving-a-test) of this pipeline from the
execution's exchange and moves the flow to **Tests** with the new test
picked. Tenant admins and developers can save; the exchange must still
be stored.

**Replay this request…**, the send icon on the selected row, and **Send
request** in the page's bar while this tab is shown open the [Replay
screen](replay.md#replaying-from-a-pipeline) on that exchange, or on a
connected exchange's [stored copy](replay.md#from-the-stored-copy) once
it is gone. On another tab, or with nothing picked, **Send request**
opens the chooser a row's send icon opens in the pipelines list: a
**Recent** tab with the connected exchange and the newest executions, an
**Examples** tab with the pipeline's API examples, and a [new
request](replay.md#a-new-request) below them. They need the `developer`
or `tenant_admin` role, and a private pipeline has none of them. A
replay's row has a **replay** badge.

### History in the flow

**History** lists the pipeline's versions left of the diagram, newest
first, 20 to a page: revision, created or updated, when (in your
timezone) and how many fields changed. The current revision is marked
**current**, the one drawn highlighted. Ticks survive a page change.

- **Click a version** to draw the pipeline at that revision, read-only.
  Its details list the fields that save changed; **Restore revision**
  (for members who may write pipelines) saves it again as a new
  revision.
- **Tick two versions** to compare them: the newer is drawn with each
  step **added**, **changed** (settings, description, enabled state,
  error policy, timeout, a choice's branches) or **moved**, marked in
  words and colour; a bar names removed steps, and the Pipeline and
  Match boxes say **changed** when theirs did. Steps are matched by id.
  **What changed** names each marked step with what changed in it (its
  description, timeout, error policy, or the setting by name, such as a
  Request step's `retry`), so a change reads without finding its mark on
  a zoomed-out diagram; a click on a step's name picks it.
- **Text** shows the two revisions as an export writes them (without
  tests, which are not versioned) as a line diff, naming each proxy
  user beside its id; **UI** goes back and
  **Clear** drops the comparison. In the Text layout the comparison is
  always the line diff.

Each version says under its date which task it was made for (**For**
and the task's title), and the drawn revision's panel lists those tasks
under **Made for**, each linked to its task and its request; a
comparison lists the tasks of every save between the two. A save is
linked by itself to the task it was made for: an assistant's to the task
it started in that conversation, a person's to their one working task
(with several, to the one whose request's flow runs this pipeline;
otherwise to none). When a save was missed or linked wrongly, a tenant
admin or a developer fixes it here: **Link to a task** picks one (the tasks of the
requests that run the pipeline first; **Cancel** closes the picker), and **×** beside a task takes the
link away. A link made by hand says who made it. See
[Pipeline changes](work.md#pipeline-changes) for the task's side.

In a request's draft, **Draft** is the top row and History opens on what
the draft changes since the revision it was made from. See
[Pipeline drafts](work.md#pipeline-drafts).

In Parallel and Text, an earlier version is drawn on the diagram; the
layout comes back with the current one.

A clicked step opens a second tab beside the revision's panel and stays
picked across revisions by step id. History edits nothing: opening it
leaves edit mode (the draft stays), and leaving it draws the flow as you
opened it. A new pipeline has no History, nor does an installation
whose licensing leaves out version history.

### Tests in the flow

**Tests** lists the pipeline's [tests](#pipeline-tests) left of the
diagram, 20 to a page, oldest first, and runs them as the editor's
**Run all** does: on the draft the flow draws, else the saved pipeline,
sending and storing nothing.

- **When they run.** When you open the tab and after every draft change,
  yours or an assistant's; while the draft has unsaved changes they run
  on the other tabs too. **Run again** runs them anyway.
- **What a test shows.** That run's result in words and colour
  (**Passed**, **Failed**, **Error**, …) and its latest stored run
  (**Saved:**).
- **The failure count.** The **Tests** tab carries a failure count that
  follows the draft as you edit in **Configuration**; without unsaved
  changes, and until the first run ends, it comes from the stored runs.
- **A draft the flow does not draw.** When the pipeline has a draft the
  flow does not draw (someone else's, or one you left), a note says the
  flow and its tests show the saved pipeline until you open
  **Configuration**.

While there are tests, one is picked: the last you picked, else the
first on the page. Its run is drawn on the flow:

- steps marked or faded;
- **Request** with the test's method, **Response** with how it ended;
- each step the test mocks or asserts on with a purple band along its
  top and its facts as pills (`Mocked 200` on the **Upstream**, with how
  many of the assertions on the request sent there passed, a Request
  step's mocked statuses, `Spy: 1 passed`, how many other assertions
  passed), each in words;
- **Response** outlined in the same purple when the test asserts on what
  the client gets, with how many of those assertions passed under it.

A switched-off assertion is not counted.

The strip under the diagram has the picked test's run: how it ended,
**Run again**, each expectation that failed and why, and every step with
its outcome and time (**did not run** for one the request did not
reach). Click a step's row to pick it.

The picked test's details on the right show the request, the outcome,
the failed expectations in Parallel (there and in the strip, shown as the mask for a member who sees values
masked; for anyone else, each value the tenant's lists hide reads as its
token, in review too), **History**, **Check staleness**, **Delete** and
**Edit** (**View** if you may not change tests); a clicked step gets a
tab beside **Test**. In Parallel and Text the details sit under the
list.

A click on a node shows, read-only, what the test has of it; the step's
own settings stay on **Configuration**:

- **Request**: the test's method, URL, headers and body.
- **Upstream**: its mocked answer, a Called assertion and assertions on
  the request sent.
- **A Request step**: its mocked answers in call order, a Called
  assertion and assertions.
- **Any other step**: a Called assertion and assertions.
- **Response**: the test's expectations with their latest results.
- **No node**: the test's name, labels, enabled state, **Store seed**
  and **Ignore** tabs, **Last run**, **History** and **Check
  staleness**. The strip under the diagram lists each expectation that
  failed and why, with **Expected and actual** (JSON or XML formatted,
  with a copy button).

**Edit** (only for members who may change tests) does three things:

- It puts a bar above the diagram with the test's name, **Run** and
  **Take result as expectations**.
- It puts **Save**, **Discard** and **Done** in the footer where the
  pipeline's **Save** and **Discard** go (with a note beside **Save**
  while the test has no expectations to save).
- It makes the column's fields editable. **Add Assertion** opens the row
  it adds.

While a test is edited:

- The pipeline cannot be edited: its draft stays drawn and the tests run
  on it, and in Parallel and Text its editor is read-only.
- **Save** keeps the test, updates the list and runs the tests again; it
  is greyed out until something changes, except on a new test.
- With unsaved changes, **Done**, another test, tab or layout, and
  closing the Workbench tab ask first (**Keep editing** or **Discard and
  close**), as the browser does before you leave.

When the test is saved elsewhere while it is open (a verdict in **Review
failures**, **Accept new result**, another member), the editor reads it
again when the review closes or you come back to the tab. With unsaved
changes it keeps them and says the test changed elsewhere, as it does if
a **Save** is refused for that reason: **Read it again** drops your
changes for the saved test, and **Keep my changes** keeps them, so the
next **Save** writes them over it.

A step's assertions are listed one line each with how the latest run
went; open a line to edit it (a failed one starts open). A step's
**Spy** watches it without changing the run; a **Mock** replaces it
(Request steps and the Upstream). The node sums the spy up, as
`Spy: 3 passed`. A spy holds:

- **Input** and **Output**: what went into and came out of the step, by
  side and part (method, URL, a header, the body or the JSON body;
  status, a header, the body or the JSON body).
  - **How each part is checked.** **Body** is checked as a test's body
    assertion: equals (with **Ignore fields** and **Normalize JSON**),
    contains, a regular expression, a JSONPath, a JSON Schema, empty or
    not empty. **JSON body** checks one field at a JSON path, and the
    other parts are checked with **equals**, **contains**, **exists** or
    **matches**.
  - **The recorded value.** Each row shows what the latest run
    **Recorded**, and a new row starts with it.
  - **A failed equality** shows its **Diff**, with **Ignore** per
    differing field of a whole body; **Accept recorded value** (in edit
    mode) and **Accept new result** (in the review, for every such row)
    take the recorded value, while contains, patterns and schemas stay
    as written. The **Response** node offers the same for a status,
    header or body.
  - **A step that did not run** fails its Input and Output.
  - **What a step sees depends on its phase**: a head step (a Rewrite on
    headers, a condition) the method, URL or status and headers; a body
    step (a Script, a Transform) the body only, its first 64 KB and only
    if text; an answering step has the answer as its Output; a Request
    step's Input and Output are the message it passed through (its call
    is in its **Mock** and **Step result**); the Upstream has neither
    (**Assertions on the request sent** and its **Mock** cover it).
- **Called**: **exactly** a count, **at least** a count, or **never**.
  A step counts once per run (a retry inside it is one run; a step run
  in both the request and response phase counts the larger); a step not
  reached, skipped or disabled counts 0.
- **Other assertions**: a **Step result** checks something the step
  recorded beyond its message, such as a store's key, picked from the
  latest run with its value (timings left out); before a first run you
  can type the field's name. An **Outcome** can no longer be added; a
  saved one keeps working. A step in a called pipeline can be asserted
  on where the flow draws it; a step without an id cannot hold
  assertions.

While editing, **Suggested** offers assertions for the step or the
Response (Output and Input first, changed values before unchanged ones),
filled from the test's latest run, else its recording, else the previewed
exchange (the tooltip says which), leaving out ones the test has. A new
row starts with the recorded value, so it passes on the next **Run**; a
body **equals** starts with the whole body, as it was.
Header names, JSON paths and values complete from the same data. Masked
or `[REDACTED]` values and credential headers' values are never
suggested; nothing is for a member who sees values masked.

In the Tests tab the layouts show the test, never the pipeline:
**Parallel** in columns beside the list (the test, its request and
answers, its expectations; under **All expectations**, **Steps** lists
the steps with what the test has of each, and each mock is under
**Answers**), **Text** as YAML (name, request, answers, store seed,
expectations, ignores) in the diagram's place. Both are read-only until
**Edit** and then work on the same draft as the diagram; in Text,
**Horizontal** or **Vertical** go back to the diagram without asking,
unreadable text changes nothing and says why on its line, and a reload
goes back to the diagram.

The tab also does what the editor's **Tests** panel does: **Run and
save** (runs on the saved pipeline and stores the results), **Save as
test** (from the previewed exchange, not a copy) and **New test** (by
hand, edited on the flow), **Accept new result** under a failed test,
**Delete** in the picked test's details, **Schedule**, and **Check
staleness**, whose **Review updates**, like **Review failures**, opens
the review on the Pipelines page, or, with the flow in the Workbench,
over the Workbench, closing back to the flow's tab. Everything but the
runs and History needs a member who may write tests.

### Wrappers

A pipeline earlier in the order whose Implementation is Continue runs
around the ones after it ([how pipelines nest](#how-pipelines-nest)).
**Wrappers**, under **Show** in the toolbar, draws them as frames with
their own Before, Implementation and After, the next pipeline inside
each right after its Continue and the pipeline you opened innermost,
outlined in blue. A wrapper marked **wraps** takes every request this
pipeline takes; **may wrap** takes some, depending on a header, query
parameter or pattern, decided per request. A wrapper's name opens its
flow. With no wrappers **Show** says so instead of offering the
switch. **Wrapped by** in the [Summary](#the-summary) lists them, each a link
to its flow with the inner parameters it takes (what an **Outer pipeline
parameter** here may write) and **Show around**, which draws that one around
the flow; **Hide** on a drawn wrapper's frame takes it off again. The
switch draws or hides them all.

### Called pipelines

**Called pipelines**, under **Show** in the toolbar, draws each called
pipeline inside its Call step,
marked **called**: its Before, Implementation and After (its host,
conditions and priority do not apply there). Called pipelines' own Call
steps open the same way a few levels deep; a call back into a pipeline
already on the way down is not drawn again. Their steps open details
like any other and, on the preview, show what the Call recorded of them;
the called pipeline's name opens its flow. A Script step that calls
pipelines with `pipeline.call` names each on its card, each a link to
its flow, and the switch draws them inside it too, one below the other
in the order the script names them; on the preview each shows the last
call the script made to it. A name no pipeline has stays plain text and
draws nothing. The outward arrows on one step open just its callees,
**Hide** on an open one closes them with all they hold; the switch opens
all when some are closed and closes all when all are open. While some
are closed, **Calls** under the pipeline's card lists the pipelines its
own steps call (a Call step's, and each `pipeline.call` of a Script),
each a link to its flow with **Show inline**, which draws that one inside its
step.

A Call step's details list the **Inputs** it gave, each as
`input.<name>` with the value it resolved to on the exchange, masked as
a variable of that name. The pipeline executions show them on the Call
step too, and on a For each step the inputs its iterations share.

#### Tests in a request's draft

In a [request's draft](#live-saved-and-drafts-for-requests), **Tests**
lists the tests written for the request first, marked **this request**,
then the pipeline's own. All of them run on the request's drafts, so you
see what the change breaks before it is live. **New test** and **Save as
test** there make tests for the request: they stay with the draft, do not
count for the pipeline, go when the draft is discarded, and become the
pipeline's own when the draft is put into it. The
pipeline's own tests are changed on the pipeline, not in the draft. **Run
and save** keeps the results with the draft.

On the pipeline itself, its **Tests** end with **For open requests**: the
tests that requests hold for it, by request, each with the outcome of its
last stored run on that draft. The request's title opens its draft there.

### Moving around the flow

- **Configuration**, **Tests**, **Alerts**, **Executions** and
  **History** are the pipeline's sections, in the sidebar. A section says
  how many tests fail (**2 failing**), how many alerts are open (**1
  open**) and how many alert rules a request's draft changes (**1
  changed**); one that cannot be opened now says why when you point at
  it. **Main menu** above them goes back to the app's own menu.
- The page's bar has the way back to the list, the layout switch
  and **Send request**, in every layout and section. Where the bar is
  narrow they show their icons only. The foot has what is saved, what is
  not, **Discard** and **Save**. The **Preview** menu and **Inputs** are
  in the strip under the diagram.
- A pipeline opened in the [Workbench](workbench.md) has the sections and
  the layout switch in a row at the top of its tab instead, with the
  saved revision under them.
- **Horizontal** and **Vertical** turn the flow left to right or top to
  bottom (in vertical, a container's lanes sit side by side).
- **Parallel** shows [the Parallel layout](#the-parallel-layout) instead of the
  diagram, with its Save at the foot; the selected step is brought into
  view, and the last card you click or type into is selected when the
  diagram comes back. Each column scrolls by itself. **History** and
  **Tests** stay in the sidebar, and there is no toolbar, as there is no
  diagram.
  In **Tests** and **History** the list is the first column (Tests
  replaces the details column, History folds the preview). On
  **Executions** and **History** the editor is read-only. A comparison
  marks the cards **added**, **changed** or **moved** and rings the
  sections that hold them, with removed steps listed above. A new
  pipeline and an earlier revision have no Parallel.
- **Text** shows the pipeline as YAML, as an export writes it but
  without the tests, beside the preview; a Script's source is coloured
  as Lua. As you type a key it offers the keys that fit (the
  pipeline's, a step's, a container's, a branch's, a catch's, a plugin's
  settings in `configuration`), then the values a field takes (a plugin,
  a pipeline for `pipeline_name:`, an error type in `errors`);
  **Ctrl**+**Space** opens the list anywhere. A new list item (`- `)
  offers whole entries (a parameter, a step of each plugin, a container,
  a branch, a catch, a condition), and **Tab** moves through the parts
  to fill in. Point at a key or plugin for help; inside a Script you get
  the Lua editor's completions. Where the [assistant](assistant.md) runs
  on an API backend for you and neither the tenant nor you switched it
  off, **Alt**+**\\** proposes text at the cursor, dimmed until **Tab**
  takes it (**Esc** or another key drops it); with the **Suggest** switch
  on, a pause in typing at a line's end asks by itself. Write a comment
  (`# add a step that sets X-Request-Id`) and pause: the suggestion
  carries it out.
  **Find in text**, above the editor, marks every match of what you type
  (any case): **Enter** and **Shift**+**Enter** step through them, and
  **Ctrl**+**F** (**⌘F** on a Mac) in the editor goes to it with the
  selected text.
  Changes go into the draft as you type and the preview reruns; steps
  added without an `id` get one. Text that cannot be read (broken YAML,
  an unknown field or plugin, a top-level key such as `before:` written
  twice, a key a step does not have, such as a setting written beside
  `configuration:` instead of under it) changes nothing: a red dot marks its line
  with the reason at the line's end, an open bracket or quote is marked
  where it opened, a banner repeats the problem (or counts the lines to
  fix), and the browser asks before you leave while it stands. The
  save's own checks (a step's settings, a script that does not compile,
  marked on the script's line) are marked too but do not hold the change
  back. Comments and key order are not kept: when someone else changes
  the pipeline, the text is rewritten. Not offered for an earlier
  revision.
- The layout is part of the address (`?pipeline_layout=horizontal`,
  `vertical`, `parallel` or `text`), and the tab too
  (`?pipeline_tab=tests`, `executions` or `history`), on the flow page
  and under a Workbench tab; both go along to a reload, a shared link and
  the next pipeline you open. Without a layout the flow opens in your
  **Default editor layout**
  ([your account](your-account.md#preferences)). A tab
  the pipeline does not offer opens Configuration, as does a flow opened
  on an exchange or an earlier revision.
- Drag a side panel's inner edge to resize it (or focus it and use the
  arrow keys; double-click for the default). The widths are kept in this
  browser, and the test editor's flow works the same way.
- On a narrow page, or with the assistant open, the panel right of the
  canvas takes less room by itself. Where there is no room for both, it
  lies over the canvas, and **Details** at the right edge folds it away
  and brings it back; so does a click on a step.
- Drag the canvas to move it; **Ctrl** (**Cmd** on a Mac) with the wheel,
  or a pinch, zooms at the pointer. The keys **+**, **-**, **0**, **F**
  and the arrows do the same with the canvas focused. The view stays as
  you left it across tabs until a reload.
- The toolbar over the canvas has zoom out, the percentage (back to
  100%), zoom in, **Fit**, **Fullscreen** and **Show**: what the canvas
  draws besides the pipeline's own steps ([**Wrappers**](#wrappers),
  [**Called pipelines**](#called-pipelines) and **Inline diff**), with how
  many are on. Drag it by its handle to any corner, or click the handle
  (or press **Enter** on it) for the next corner; this browser remembers
  which. **Fullscreen** shows the canvas alone, with the layout switch in
  the toolbar; **Esc** leaves, and so does picking **Parallel** or
  **Text**.

The flow redraws when someone saves the pipeline, a wrapper or a called
pipeline. With the pipeline open in your editor it follows your draft
at once, on the page and in a Workbench flow tab while shown (a tab
shown again reads everything afresh).

## Pipeline tests

A pipeline test keeps one recorded request with what the pipelines did
to it, and replays it through the pipelines with the recorded answers in
place of the upstream. Saving, running, reviewing and scheduling them is
on [Pipeline tests](pipeline-tests.md); the flow view shows a pipeline's
tests on its [Tests tab](#tests-in-the-flow).

## Executions

The [**Executions**](app:/pipelines?pipelines_tab=executions) tab lists
one row per pipeline that matched a request, with each step's outcome.
Interpreted, every match is recorded, in the background after the
request has gone on; a compiled version records them only when compiled
with **Record pipeline executions**.

The **Started by** filter chooses which executions the list holds.
**All**, the default, lists every execution; **Traffic** lists those of
requests and calls; **Trigger** lists those of
[trigger](pipeline-triggers.md) runs, which are recorded under
`http://triggers.alternera/<trigger name>`; **Async step** lists those
of [Async](plugin-async.md) steps' runs, recorded under
`http://async.alternera/<pipeline>/<step>`. A run of an Async step's own
steps is one row of the pipeline that holds the step, marked **async
run**; expanded, its **Starting exchange** opens the exchange whose step
started it. The other filters narrow the choice shown, and **Clear**
resets them all, **Started by** to **All**. An exchange ID filter lists
that exchange's executions whatever **Started by** says.

The sidebar has two quick filters, **All executions** and **Failed**,
which set **Status**. Their counts cover the time range and the other
filters, up to the tenant's **Max scan rows** (pointing at one says so),
and follow new executions within a few seconds.

### Checking that a pipeline fired

Find the request on the monitor's [HTTP](app:/monitor?monitor_tab=http)
tab: its **Pipelines** badge says whether pipelines acted on it and
opens their executions, in the order they ran, as a
[Workbench](workbench.md#exchange-tabs) tab; here, **Exchange ID**
filters to the same rows. No row for a request you expected means the
host pattern or a condition did not hold, the pipeline is disabled, or,
on a compiled tenant, the active version predates the pipeline or was
compiled without **Record pipeline executions**.

| Column      | Meaning                                                      |
|-------------|--------------------------------------------------------------|
| Timestamp, Host, Method, Path | From the original request                  |
| Pipeline    | Its name and the revision that ran; a pipeline deleted since shows its last name, marked **(deleted)** |
| Client      | The signed-in client of the exchange it ran on, by its name, else its reference ([per-client usage](search.md#per-client-usage)); `-` for a request that did not sign in. Shown on wide windows only |
| Status      | **Success**, or **Failed** with the error in the tooltip     |
| Mode        | Interpreted, or compiled with the version number             |
| Engine time | The whole evaluation's time, repeated on every row of a cascade |
| Reductions  | The work this pipeline's own steps did, all phases ([step outcomes](#step-outcomes)) |

Filters: **Pipeline Name** (a substring of the current name), **Host**
and **Path** (substrings of the full original URL), **Exchange ID**
(exact), **Status** (All, Success, Error), **Environment** (the
environment the exchange ran in:
[**Saved**](variables-and-auth-profiles.md#saved-and-live) and, where
licensing covers [environments](variables-and-auth-profiles.md#environments),
each of the tenant's; **None** for Live, or **Any**) and
the time range, from
**Last 1 minute** to **Last 30 days** or **Custom**, with **‹ ›** to
step to the window before or after, by default **Last 1 hour**. In the text filters `|` separates alternatives. Rows
arrive live, twenty per page; **Pause** freezes the window and counts
**N pending**, **Resume** reloads, and a banner offers **Go to Page 1**
when rows land while you are on a later page. Filters, range, expanded
rows and page are kept in the URL; a page past the end opens the last
one, and a filter change returns to page 1. With text filters set, the
scan is capped to the most recent rows and a notice gives the times
searched and points to [Search](app:/search) for older history; a query over five
seconds is abandoned with a message.

**Open in Search** takes the filters and the range to the Search page's
[**Pipeline Executions**](search.md#pipeline-executions) type and runs
the search there, which searches the whole history and charts the executions per pipeline:
succeeded and failed per bucket, the time in each pipeline's own steps,
and the response time of the exchanges they ran on.

An expanded row shows one execution. On the left: **Steps** with their
outcomes, then the execution's details in groups that fold, each
remembered per browser: **Summary** (any **Execution Error**, the match
**Status**, **Conditions Matched** or **No Match**, **Result**, time and
method), **Pipeline** (its name, description, revision, priority and
**Evaluation Mode** badge), **Client** (the exchange's **Client**,
**Client ref** and **Usage Plan**, only when it had one, and the
**Environment** it ran in), **Timing**
(**Total Pipeline Engine Time** against **Pipeline Evaluation Time**,
**Step Reductions**) and **Identifiers** (the execution, exchange and
request ids with copy buttons). On the right (below on narrow screens), **Changes
on this exchange** shows the request and response before and after the
pipelines, as recorded and masked
([what the pipelines changed](recording.md#what-the-pipelines-changed)),
read when the row opens; an exchange retention removed says so. **View
Exchange** opens the exchange as a [Workbench](workbench.md) tab and **View pipeline** opens the
pipeline's flow on it, as its **Linked exchange**. A deleted pipeline
shows as `Pipeline 1234abcd...`. The same details open from the
monitor's HTTP tab and from Search.

### Step outcomes

**Steps** lists each step with its side, [step id](#step-ids), plugin
and outcome, nested as in choices and tries (the execution's
`summary.steps`); an execution recorded before steps had ids, or by a
version compiled before then, shows the plugin alone. Descriptions are
not recorded.

| Outcome       | Meaning |
|---------------|---------|
| `applied`     | The plugin ran. Below it, what it changed: each header, query parameter, part of the URL, variable or body it set, added or removed, with the value before and after (masked as the exchange's are); and what it recorded, such as a Configuration step's **overrides** |
| `unavailable` | The plugin is not installed or is turned off, or the stored settings could not be prepared (an API definition or schema it names could not be read, for one), and the step's **on failure** is **go on**: it did not run and the exchange carried on; the error is shown. Otherwise such a step is `failed` with type `step_unavailable`, and the exchange fails closed |
| `failed`      | The step failed; its error type and message are shown. Under **on failure: go on** the exchange carried on without it, otherwise [the error was handled or the exchange failed closed](#when-a-step-fails) |
| `branched`    | A choice; the branch it took (its number and its description or id, `otherwise`, or none) |
| `caught`      | A try's catch ran for a failure in it |
| `called`      | A Call pipeline step; the called pipeline's step outcomes are listed under it |
| `responded`   | A Respond step answered the exchange |
| `skipped`     | The step had nothing to do in that phase, or a body phase skipped the body, with the reason |
| `streamed`    | The step changed the body as it passed, without holding it ([streaming](#streaming-the-body)); it shows the bytes it took and gave |
| `disabled`    | The step is [disabled](#disabling-a-step); it did not run |

Each step that ran shows its time per phase, and its **reductions**
(`12.3k red`, exact in the tooltip): the work the Erlang VM counted for
it, which, unlike time, does not grow when the machine is busy, so it is
the figure to compare across changes. A Call step shows neither (the
called steps show theirs), a streamed step counts its work on the whole
body but not the time the body took to arrive, and a Script includes the
process its script runs in. Executions recorded before the count existed
show none.

A **!** after the reductions means the count is incomplete: part of the
step's work ran outside the Erlang VM, where it is not counted. A
JavaScript, Lua or WebAssembly module step runs its program in
WebAssembly, and a Camel or Command step waits while its host process
does the work. The tooltip says how long that work took and what ran
it. Compare such steps on time, not reductions. The execution's total,
the Executions list and the exchange's pipeline time carry the same
mark when any of their steps did. Short native work most steps share,
such as decoding JSON or compressing a body, is not marked.

A step that also changed the response head shows that on a
**Response** line beneath it; a failed response step marks the
execution failed, unless the request already did. A step that wrote
[variables](#sources-targets-and-variables) lists them on a
**Variables** line as they stood after its last phase, masked as headers
of those names are (redacted ones were recorded redacted). A long value
shows its first 300 characters and **Show more**; a JSON or XML value,
also a cut one, folds under its name, kind and size and opens in the
monitor's body viewer; a set of headers opens as a masked header list. A
Request step lists each call: method, URL, status, time and a link to
its exchange. A Call step names the pipeline it called, with
**Pipeline** while it exists.

For body transformations, the list says per side whether they were
**applied**, **streamed**, left the body **unchanged** or were
**skipped** (with the reason), and names any skipped action; a body
step's line shows what its plugin recorded (a skipped step its reason,
`not_json`, `no_result`). The bodies are under **Changes on this
exchange**. When a pipeline answered or an error stopped it, the
execution says so above the steps: **Answered by** with pipeline and
step, the **Error** with its type, message and step, and **Handled by**
with the pipeline whose On error ran.

## Releases

By default a saved pipeline goes live at once. With **release control**
on, for one tenant, a save or an [import](import-export.md) stays a
*candidate*: traffic keeps the released revision until a release holding
it is activated. The switch is on the
[**Releases**](app:/pipelines?pipelines_tab=releases) tab. Turning it on
releases everything as stored, so traffic does not change; turning it
off puts everything saved live, unreleased changes included. While it is on, a save says it is not live
yet and the list marks the pipeline **Not released**. A release can
also go live in one [environment](variables-and-auth-profiles.md#environments)
alone, whether release control is on or not; the rest of this section
is about the requests that run in none. A tenant that makes no releases
can take the tab away: **Releases** is one of the tenant's
[features](tenant-settings.md#features). Members who may
write pipelines (tenant admins and developers) make the changes on this
tab; others see it read-only. The switch itself changes a setting of the
tenant, which takes a tenant admin.

**Not released** lists each pipeline whose saved revision differs from
the released one (**New** if never released); the box in its header
ticks or unticks them all. Tick what the release should hold, name it if you like, and press **Create release**: it pins
those pipelines and their tests as saved now and waits under
**Releases** as **Ready**; later saves are not in it. A release has a
version, three numbers such as `1.4.0` (major, minor, patch): the next
minor version is filled in, **Patch**, **Minor** and **Major** fill in the
others, and a version is used once. The release made when release
control is turned on, and a rollback, have none.
A release takes the Active version of every
[API definition](api-definitions.md#draft-active-and-live) and keeps it;
the form lists those versions beside the ones live now, and warns when a
definition's draft has changes its Active version does not. A release is
refused while a ticked pipeline names a definition with no Active
version, or has a step that reads a definition's `draft`; a box above the
button lists those steps, and activating a ready release that holds one
is refused too. A stored schema without a version range is read as
stored when the release is made. When a chosen
pipeline calls one you did not choose, **Calls outside this release**
names it and **Add to this release** takes it in at its saved revision;
left out, the call runs whatever is live when the release is activated.
With a ready release waiting, **Add to release** puts the ticked
pipelines into the release chosen beside it instead, as saved now; one it
holds already moves to its saved revision. On a ready release:

- **Activate** puts its pipelines live together, over what is live; a
  pipeline it does not hold keeps its released revision, so two
  releases made side by side do not undo each other. It is refused while
  a [tenant variable](#tenant-variables-and-secrets) the release's
  pipelines reference is missing here or of the other kind, checked as
  the tenant is at that moment, so a variable deleted or renamed since
  counts too: the release is marked **Needs N variable(s)** and its
  button reads **Activate…**, which opens the same forms as an
  [import's Variables
  step](import-export.md#the-variables-step). **Save variables** creates
  or updates what you filled in; **Activate** there turns on once nothing
  is missing. When the release holds what was built for a
  [request](requests.md) and the one who asked has not [confirmed that it
  works](work.md#confirming-what-was-built), the question before it
  activates names the request.
- **Touches N alert rules** marks a ready release that changes something
  one of your [alert rules](alerts.md#your-own-rules) in Live watches.
  Its button reads **Activate…** too, and opens a section under the
  list, **Release N and the alert rules in Live**, with each rule, what
  it watches now and with the release: **Will match no call** when a step
  it watches calls another path or method or is removed, **Cannot tell**
  when that depends on what is only known as the call is made (a part of
  the path filled in at run time, a host from a variable Live does not
  define, a header or query condition, or a pipeline that also runs on
  the system's own traffic), **Keeps matching** after a fix, and
  **Raises differently** for a Raise an alert step the release itself
  changes (part of the release, nothing to do). **Also watch …** changes
  the rule at once so that it matches the call before and after the
  release; **Leave it for now** and **Open the rule** leave it as it is.
  Nothing here stops the release: the button reads **Activate anyway**
  while a rule is not looked after. Afterwards a callout names the rules
  that match no call in Live now, and **Rules** says so beside
  each. A release changes no rule by itself. **Make live in…** and **Promote
  to …** check the rules that watch that environment the same way.
- **Changes N alert rules** marks a ready release that makes live rules
  [changed in a request's draft](alerts.md#rules-in-a-requests-draft), with
  their names. Only a tenant admin can activate it, or make it live in the
  environment a rule watches. A release that comes from git by itself waits
  for a tenant admin too.
- **Export…** downloads it at the pinned revisions, as **One YAML file**
  or as a **Directory, as a ZIP** with a file per pipeline, the form to
  keep in git ([a release as a
  directory](import-export.md#a-release-as-a-directory)); [moving a
  release to another
  environment](import-export.md#moving-a-release-to-another-environment)
  covers the import. Any release can be exported.
- **Delete** removes it; the saved pipelines stay. A release made live
  in an environment cannot be deleted, since that environment would go
  back to a set nobody chose.

The release that went live last is **Active**, the ones before it
**Earlier**; they stay as the log. **Roll back** on an earlier one makes
a new active release of the whole set that was live then.

**Compare** shows what a release changes before you activate it. It
opens in the Workbench: on a ready release it compares what is live with
what activating it would serve, on an earlier one what rolling back to it
does, on the active one what it changed from the release before it, and
**Compare selected with** under **Not released** what releasing the
ticked pipelines would do, the same set **Create release** pins, against
the side chosen beside it (**Live** unless you pick **Saved** or a
release). Both
sides can be changed at the top (**Live**, **Saved** or any release); each pair opens a tab of its own, and **Swap
sides** turns it round. The comparison reads from the top down:

- the counts of pipelines **New**, **Changed**, **Leaving** and **The
  same**;
- **What runs, by host**: for each host pattern where something differs,
  the pipelines it runs before and after, in evaluation order, each
  marked **new**, **changed** or **leaves**, and **order changed** when a
  priority moved them. Private pipelines, which only a Call runs, have a
  row of their own. A request also runs what a wider pattern matches
  (`*.example.com`, `*`), which has its own row;
- **Tenant variables**, when a side is a release whose pipelines
  reference any: each variable with the release's value (for an imported
  release, a plain one's value where it was exported), the value here
  and whether it is defined, missing, of the other kind or differs. It
  is information; only a missing or wrong-kind one stops **Activate**;
- **Alert rules**: the rules in Live that watch something that differs
  between the two sides, marked **stops matching**, **cannot tell** or
  **raises differently**, with what each watches before and after and
  **Open the rule**, and how many other rules about these pipelines
  watch nothing that differs. It is information; rules are not part of
  a release. A changed or removed step a rule watches says **N rule(s)
  watch this** in its pipeline's card;
- **Schemas and API definitions**: a release pins every schema and API
  definition at the revision it was made with, so each one whose
  revision differs between the sides has a line, marked **added**,
  **changed** or **removed**, with **Show text diff** for its two texts.
  A release made before releases pinned them has nothing to compare by,
  and the comparison says so;
- **Pipelines**: a line per pipeline that differs, with its revisions and
  how many steps were added, changed or removed. Open one for its steps
  (marked as History marks them), its settings old and new, and its host,
  conditions and private switch. **Show text diff** shows the pipeline's
  two revisions as the export writes them, and **Open on canvas** opens
  its flow on History with the two revisions compared (a new or leaving
  pipeline at the revision the release holds).

When the right-hand side is a ready release, you can change what it
holds from the comparison, which is then read again:

- **Remove from release** takes out the pipelines whose box is ticked;
  the box above the first card ticks them all.
- **Release N holds**, under each card, picks the revision the release
  holds: the latest save or an earlier one since what is live, or **Not
  in this release**.
- Inside an open card each change has a tick too: tick the ones to take
  out (a step added, changed or removed, a setting, the host, the private
  switch, the conditions) and press the card's **Remove from release**.
  The changes stay saved, just not released: since a release holds whole
  revisions, this saves the pipeline twice, first as the release held it
  without those changes, which the release then holds, then as it was
  saved. Comparing the release with **Saved** afterwards shows just what
  you took out, and both saves are in the pipeline's
  [history](#history-in-the-flow). A Throttle, Circuit breaker or
  Response cache and its Close are ticked together, since one without
  the other is refused on save; any other refusal says why. Ticking a
  container step puts back its own settings, not the steps inside it,
  which have ticks of their own.

A release must hold a pipeline, so the last one cannot be removed;
delete the release instead. An activated release cannot be changed.

Disabling or deleting a pipeline takes effect at once, without a
release. Mocks and spies are not part of releases: they go live when
saved. Pipeline tests and the editor's preview run what is saved, and
so do the pipelines they call, released or not; a
[compile](#compiling-a-version) takes what is released.

**Trying a release first.** Requests in a named
[environment](variables-and-auth-profiles.md#environments) run what that
environment serves, not what is live here, so a release is tried by
making it live in one before activating it. **Make live in…** on a ready
release lists the environments that take releases, where licensing
covers environments; picking one serves that release's pipelines over
what the environment ran, to its requests alone, and the release stays
**Ready** here. An environment that follows saves runs every pipeline as
saved, released or not. Every tenant has one,
[Saved](variables-and-auth-profiles.md#saved-and-live), built in and
free of licensing, so a saved change is tried on real traffic by sending
it there before a release makes it live. Which environment a request runs in comes from
its client, else its reverse site, so a tester's client or a
second hostname for the site reaches it.
[Replay](replay.md#replaying-from-a-pipeline) picks the environment for
its one request. A release made live in an environment cannot be
deleted. **Promote to …** moves a release on to the next environment in
the tenant's order, Live last, and **Roll back in…** takes an
environment back to a release it ran before; the **Environments** strip
above the list shows what each one runs
([Promoting through the environments](variables-and-auth-profiles.md#promoting-through-the-environments)).

A request in an environment that follows saves runs its pipelines
interpreted, so it is slower than live traffic on a compiled tenant. In
an environment that takes releases, each release made live there is
compiled in the background where licensing covers compiled pipelines;
its requests run interpreted until the compile is done, then compiled
([Compiled environments](variables-and-auth-profiles.md#compiled-environments)).
A request in a named environment shares the tenant's upstreams with
every other request, so a call it makes reaches the real one. Its
[stores](caching-and-store.md#the-stores-tab) have the tenant's names and
settings, but entries of the environment's own.

On a tenant with an active compiled version, turning release control on
releases the revisions that version was built from, which is what the
tenant serves; a pipeline saved since shows as not released. An
activation or rollback switches the tenant to interpreted at once, so it
reaches traffic straight away, and a compile of the released pipelines
starts in the background and activates when done (without the compile
licence the tenant stays interpreted). Activating an older version by
hand serves it whatever was released.

A program does the same through the [API](api.md)
(`/tenants/:tenant_id/pipeline-releases`) or the [MCP
tools](mcp.md#tools), with this tab's roles: list, create, activate,
export, delete and the **Release control** switch,
so a tenant built by a
script can end with a release live. Turning release control on that way
releases what is served, as the switch here does.

## A pipeline as the engine sees it

In the default *interpreted* mode the engine keeps each tenant's enabled
pipelines in an in-memory cache, every step's settings prepared once by
its plugin, and walks them in priority order for every request whose
host matches at least one host pattern; a [Call
pipeline](plugin-call.md) step finds its pipeline in the same cache.
Saving, enabling, disabling or deleting a pipeline clears the cache, so
a change applies to the next request without a restart.

Compiling pipelines and activating a version are gated by the
`compiled_pipelines` licensing feature; without it the compile controls
are not shown and the tenant runs interpreted, which needs no
configuration. A version active when a licence lapsed keeps serving
([after a licence lapse](#after-a-licence-lapse)).

Compiled, the pipelines become one Elixir module per version, named
`Alternera.CompiledPipelines.Tenant<id>_v<N>` (the tenant id
without hyphens). Each pipeline is a function clause whose head carries
what can be proved before any code runs (an exact host, an explicit
port, a path equality or prefix, a single method, and header or query
equality with a concrete value), and the runtime turns those heads into
a decision tree, so matching costs about the same whether the first
pipeline or the last one fires. Everything else (wildcard and regex
hosts, Contains and Regex operators, client IP, protocol, a presence
check, a negated condition) is checked in the clause body by the code
the interpreted matcher runs, so both modes agree by construction. Each
step's prepared settings are written into the module and its plugin runs
them as when interpreted. A **Continue** cascade is compiled too: a
matched pipeline's steps run and the remaining pipelines are matched
against the transformed request. A pipeline a compiled pipeline calls
runs interpreted, from the cache, which a call fills when it is empty.

## Compilation status [pro]

With the `compiled_pipelines` feature licensed, a tenant admin, a
developer or a super admin sees which version is active on a button in
the toolbar of the [list](app:/pipelines?pipelines_tab=pipelines), with
a word when it needs a look; it opens the compile controls in place.
Other members do not have it.
**Compile Pipelines** is disabled while a compile runs or while the
tenant has no enabled pipeline. It opens **Compilation Options**:
**Version Name** (optional), **Record pipeline executions** (on by
default; writes Executions rows), **Record HTTP exchanges** (on by
default; shown as the **Recording** badge, while the streaming
forwarders record by the tenant's recording settings regardless) and
**Enable debug mode** (off by default; it adds two log lines and nothing
else).

### Compiling a version

Compiling stores a new version of the tenant's enabled pipelines (the
released revisions, under [release control](#releases)) with its
bytecode and source. A fresh version is inert until activated, so
compiling is safe on a running tenant. A compile is given sixty seconds,
and a tenant compiles one version at a time ("Compilation already in
progress").

### Selecting a version

The version picker lists the newest versions up to the tenant's
`compiled_versions_to_keep` (200 by default), always including the
active one, plus **None (Use Interpreted)**, which returns the tenant to
the interpreted matcher. Selecting does not switch; **Activate** does,
and is also how you roll back: pick the previous version and activate
it. **Source** downloads the selected version's generated Elixir as
`pipelines_<tenant>_v<N>.ex` (the tenant id's first eight characters);
the bin deletes it, switching the tenant to interpreted first if it is
active. The cleanup worker prunes versions beyond the count but never
the active one or one pinned to a client.

Badges describe the selected version: **Active**, **Metrics** (pipeline
executions recorded), **Recording**, **Debug** or **No Recording**. Two
warnings show whichever version is selected: **Last compile failed**
(hover for the error; **Last compiled** keeps the last success) and
**Pipelines changed**: a pipeline was saved or deleted after the active
version was compiled, and that version keeps serving the old pipelines
until you recompile. It appears as soon as a pipeline changes, also in
another tab, over the API or by an import, and never without an active
version, since interpreted matching uses every save at once.
**Recompile needed** means the active version was compiled under older
matching rules, which an upgrade can bring: the proxy does not run it,
matching interpreted until you compile and activate a new version; hover
for the two rule versions. On a multi-instance installation another
node picks up an activation within five minutes, through its own cache.

Through MCP, `compile_pipelines` compiles, `activate_compiled_pipelines`
with a version activates it and with a null version returns to
interpreted, as does `deactivate_compiled_pipelines`, and
`get_pipelines_compilation_status` lists the versions. Which version a
client gets can also be pinned per client: [pinning a version to one
client](members-and-clients.md#pinning-a-version-to-one-client).

### After a licence lapse

Nothing on the proxy path checks the licence, so an active version
keeps serving. While a version is active the controls stay, with a notice
in place of **Compile Pipelines**, **Source** and the bin, and
**Activate** only for **None (Use Interpreted)**. Once None is active
they are gone; stored versions are kept for when the licence returns.
Activating or deleting a version is refused with "Compiled pipelines are
not covered by the current licence. Only None (Use Interpreted) can be
activated." The MCP tools follow the same rule:
`deactivate_compiled_pipelines` and `activate_compiled_pipelines` with a
null version stay open, `compile_pipelines` and
`activate_compiled_pipelines` with a version number do not.
