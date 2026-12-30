---
title: Pipeline triggers
section: Traffic control
order: 12
summary: Run a pipeline on its own, on a schedule (a cron expression, an interval, or continuously) or once for each message a source delivers, with each run recorded as an exchange.
verified: "0.9.0"
---

A pipeline normally runs when a request reaches it, or when another
pipeline calls it. A trigger runs a pipeline on its own, and comes in two
kinds:

- A **schedule** runs it by the clock: at the times of a cron expression
  (**Cron**), at a fixed interval (**Interval**), or over and over
  (**Continuous**).
- A **source** trigger runs it once for each message a source, such as a
  queue, delivers ([Source triggers](#source-triggers)).

The triggers are on the [**Triggers**](app:/pipelines?pipelines_tab=triggers)
tab of the Pipelines page. **New** there offers the two kinds, **New
schedule** and **New source trigger**, and each opens an editor of its
own. A trigger stays of the kind it was made as: a schedule can move
between cron, interval and continuous, but not become a source trigger,
nor a source trigger a schedule; make a new one instead.

## What a run is

A run calls the trigger's pipeline the way a Call step does: the
pipeline's Before, its own Implementation steps and its After run, with
the trigger's inputs as the pipeline's call inputs. The pipeline's
upstream is never contacted, whatever its host, and a private pipeline
runs like any other. What the pipeline returns (a Return step's value, or
what its last step made) is the run's answer.

A failure no Try caught goes to the pipeline's **On error**, as it would
for a request the pipeline matched, and what On error answers is the
run's answer. `error.step_id` names the step that failed, as it does for
a request, so an On error written for traffic answers the same way. When
On error does not answer, the run fails and answers 502.

Each run is an exchange on the forward side, made as the trigger's
client and recorded under `http://triggers.alternera/<trigger name>`. The
calls the pipeline's Request steps make are exchanges of their own, under
the run's exchange and in its trace, so the Monitor shows a run and
everything it did together.

A run ends one of three ways:

- **Done**: the pipeline answered.
- **Empty**: the pipeline returned nothing. A pipeline that reads a
  queue itself returns nothing when its poll brought no message.
- **Failed**: the pipeline failed, a required input had no value, the run
  took longer than its timeout, or the pipeline is disabled or gone.

## The Triggers tab

The list shows each trigger's pipeline, its timing, whether it is on,
its last run and its counts of runs done, empty, failed and skipped. The
pipeline's name opens it in the Workbench. The timing's badge names the
mode, in one colour for schedules and another for source triggers. A
change between the schedule modes keeps the counts. An enabled cron
trigger also shows its
next run. Every time on the tab, the next
run and the time of each past run, is in your own time zone (set in your
user settings), whatever zone the trigger's cron is read in; the
**Last run** and **When** headings name that zone. A
trigger's last runs, with the error of each failed one, are kept even
when its runs are not recorded. The error is the start of the run's
answer, redacted and masked by the tenant's
[privacy](recording.md#masking) rules; for a trigger that does not record
its runs it is only the status. **Run now** starts one run at once, also
of a trigger that is off, so you can try a trigger before switching it
on; its timing stays off. Its run counts toward the failures in a row
as any other does: one that works clears them. A second **Run now** while
that run is going is refused. **Run now** and **Edit** are also buttons
in a trigger's expanded row.

The sidebar has quick filters: **All triggers**, **Failing** and **Off**,
each with how many triggers it leaves. **Failing** keeps the triggers
that are on and whose last run failed or, for a source trigger, whose
source fails or whose messages are being retried. The one in use is kept
in the address.

A trigger starts switched off. Switching it on starts it on one of the
proxy's instances within a few seconds.

The counts, last runs and instance shown are those of the environment
the sidebar's environment picker names (**Live** when it names none), and **Run now** runs the trigger
there. Under a trigger's name the tab says where it runs when that is
more than one place ("Runs in Live, QA; shown: QA"), or that it does not
run in the picked one.

A trigger runs the pipeline the proxy serves: an enabled one and, where
the tenant uses releases, the revision of its active release. The editor
warns under **Pipeline** when the pipeline picked is not served, a
disabled one or one never released, since every run of it fails until
it is. A source trigger's editor and its row on the Triggers tab also
warn when the tenant's **Allow body transformations** is off and the
pipeline has body steps: they fail with `body_unavailable`, so every
message's run fails and the message is retried until the setting is on
(or, with **Over the limit** set to Bypass, they are skipped).

A run is recorded as one execution of the pipeline, as a request it
matched would be, its On error's steps among its own, beside one for
each pipeline it calls. They are on the Executions tab, among those of
traffic; with **Started by** set to
[**Trigger**](app:/pipelines?pipelines_tab=executions&pipelines_source=triggered)
the tab lists the runs alone.

## Triggers in the flow

A pipeline's flow lists the triggers that run it in the **Pipeline**
panel its card opens, after the pipeline's settings (in the Parallel
layout, at the end of the Details column), each with its timing, whether it is on, its last run and, for an
enabled cron trigger, its next run in your time zone; a name
opens the trigger in the Workbench. **Schedule** and **Source** open a
new trigger of that kind with the pipeline already picked. The list is
shown for every saved pipeline.

## Where a trigger runs [pro]

A trigger runs in **Live**, the environment of requests that name none,
and with the `environments` licence also in the
[environments](variables-and-auth-profiles.md#environments) its editor's
**Runs in** ticks; an environment on another installation is not
offered, since its triggers run there. Each place runs it on its own: a trigger ticked for
Live and QA runs twice as often as one ticked for Live alone, and each
place has its own counts, last runs, failures in a row, notification and
instance. A run in an environment calls the pipeline that environment
runs (its release's, or what is saved), reads that environment's
variables and settings, counts in its stores and is recorded in it; a
source trigger's settings are filled in from that environment's
variables, so a QA consumer can read a QA queue. The tenant's **Trigger runs in
flight** counts a trigger's **Parallel runs** once for each place.

Deleting an environment takes it off the triggers that ran in it. Without
the licence triggers run in Live alone, not in Saved either, and those
ticked only for environments do not run; the environments they list are kept and come
back with it.

## Editing a trigger

- **Name**: the trigger's name, unique in the tenant: letters, digits,
  underscore, dot and hyphen (`_ . -`), at most 64 characters.
- **Pipeline**: the pipeline each run calls.
- **Run as**: the client the run's exchange is made as. It must be
  active and allowed to be acted as by pipelines. It decides whose
  exchange the run is in the Monitor and whose usage it counts as. A
  Request step in the pipeline still names its own client, and that
  user's mocks and spies are the ones its calls meet.
- **Inputs**: a value for each of the pipeline's call inputs. A value may
  hold tenant variables (`{{NAME}}`) and secrets (`{{secret.NAME}}`),
  filled in at each run. Save refuses a plain value that is an object or
  a list (write it as JSON text), that does not convert to its
  parameter's type (`three` for a number), or that a json
  parameter's [schema](pipeline-schemas.md#a-schema-for-a-json-parameter)
  refuses; a value with a template is checked when it is filled in.
- **Mode** (a schedule):
  - **Cron**: at the times of a cron expression, five fields (minute,
    hour, day, month, weekday) or six with seconds first, in the time
    zone you pick from the same list as in your user settings. A new
    trigger starts in your own time zone. Under the cron the editor
    lists its next three runs in your time zone, and names the trigger's
    zone when its clock reads them differently; a cron that never fires,
    or one that is not valid, says so there. A time that does not exist on the day the
    clocks go forward is skipped; one that occurs twice when they go back
    runs once.
  - **Interval**: every so many seconds (1 second to a day), counted
    from one run's start to the next.
  - **Continuous**: the next run starts as soon as the last one ends,
    and after an empty run no sooner than a second after that run
    started, so a poll that comes back at once does not spin.
    This is the mode for a pipeline that reads a queue itself
    ([A pipeline that reads a queue](#a-pipeline-that-reads-a-queue)).

  A source trigger has no mode to pick: it runs once for each message
  ([Source triggers](#source-triggers)), and its editor calls this
  section **Polling**.
- **Parallel runs**: how many runs may be in flight at once, 1 to 100
  (1 by default). In
  continuous mode, the number of consumer loops; in source mode,
  **Messages at once**.
- **When a run falls due while one is in flight** (cron and interval):
  **Skip** it, **Run after** the current run ends, or **Allow** it to
  start anyway while fewer than the parallel runs are in flight.
- **Placement** (continuous and source): **One instance** keeps every
  loop on one instance, **Spread** spreads the loops over the instances.
- **Timeout**: how long a run may take, 1 second to 15 minutes (a
  minute by default). A consumer's timeout must cover
  its long poll and the work on what it brought. A trigger run is held
  to this timeout, not to the pipeline's own deadline. In source mode a
  message stays hidden from other consumers for the timeout and 30
  seconds more, or longer with **Messages per poll** set
  ([Polls, holds and pauses](#polls-holds-and-pauses)).
- **Record runs**: whether runs and the calls they make are recorded.
  Turn it off for a busy trigger once it works: an idle consumer polls
  thousands of times a day. A consumer's own calls to its queue are a
  separate setting, **Record the source's calls**
  ([Seeing the source's calls](#seeing-the-sources-calls)).
- **Runs in** (with the `environments` licence): **Live** and each of the
  tenant's environments, ticked where the trigger runs
  ([Where a trigger runs](#where-a-trigger-runs)). A new trigger runs in
  Live alone.
- **Wait after an empty run** (continuous), **backoff** and **notify
  after**: after a failed run the next waits longer each time, up to the
  backoff's cap (from 1 second up to 5 minutes by default), and after the
  set number of failures in a row (5 by default) the tenant gets a
  notification, cleared by the next run that is done or
  empty. In source mode they are **Wait after an empty poll**, **Poll
  pause** and **Notify after this many failed polls or retried messages
  in a row** ([Source triggers](#source-triggers)).

A tenant may have at most **Trigger runs in flight**, set on the
[**Pipeline triggers**](app:/tenants/{tenant}?tenants_tab=performance)
card of the tenant's **Performance** page
([tenant settings](tenant-settings.md#pipeline-triggers)), trigger runs in flight: the parallel runs of all its triggers that are
on, added up. Saving or switching on a trigger that goes past it is
refused.

## One instance or many

With more than one proxy instance, a trigger set to one instance never
runs on two at once. If that instance stops normally, another takes over
as soon as its runs in flight have ended; if it is lost, the next waits
the trigger's timeout first, so a
run still in flight on the lost one has ended. A run that falls due while
no instance runs the trigger is not made up later.

A spread trigger runs some of its loops on each instance. Use it for a
queue that locks a message while a consumer works on it, so two loops
never take the same one.

## A pipeline that reads a queue

A source trigger reads a queue for the pipeline. Where no message
source fits, a pipeline can read a queue itself: a queue that is read
over HTTP with a long poll (the request waits at the queue until a
message arrives, or a time runs out) is consumed with a continuous
trigger and a pipeline like this:

1. A Request step asks the queue for messages, waiting up to its long-poll
   time.
2. A For each step goes over the messages, does the work on each, and
   acknowledges each one that worked with another Request step.
3. A Return step returns nothing when there were no messages.

A message whose work fails is not acknowledged: the queue delivers it
again once its lock runs out, and the queue's own dead-letter settings
decide when to give up on it. Let the run end well anyway, so one bad
message does not slow the trigger down for every other message.

For Anypoint MQ, an [Anypoint MQ](plugin-anypoint_mq.md#consuming-a-queue)
step does the asking, the acknowledging and the empty return itself: its
consume operation ends the run with nothing when no message comes. An
[Amazon SQS](plugin-sqs.md#consuming-a-queue) step does the same for an
SQS queue with its receive operation, and a Delete step in place of the
acknowledgement.

## Source triggers

A source trigger reads a queue for you. It names a message source, a
queue plugin that offers one, with that source's settings, and runs the
pipeline once for each message that arrives, up to its parallel runs at
once. The pipeline holds only the work: no receive, no For each, no
acknowledgement. An [Amazon SQS](plugin-sqs.md#as-a-triggers-source)
queue and an [Anypoint MQ](plugin-anypoint_mq.md#as-a-triggers-source)
queue are such sources, and so is whatever a Camel host's route consumes
(a RabbitMQ queue, a Kafka topic, a directory of files), where the
installation runs Camel hosts (the Camel plugin's page says how).

The message's body is the run's request body, a `POST` typed
`application/json` when the body is a JSON object or array, `text/plain`
when it is other text and `application/octet-stream` otherwise, so a
step reads it as any request body, held to the pipeline's **Body limit**.
The rest of the message is the call input `message`: its `id`, the body
parsed as `json` when it is a JSON object or array (left out when it is
too large for an input; the body is still there), its `attributes`, how
many times it was delivered (`receive_count`) and when it was sent
(`sent_at`). A pipeline that declares parameters must declare `message`
as an input, of type json. With **Record runs** on, each run is recorded
as its own exchange, with the message's body as its request body.

To hold messages to a schema, check the body as any request body: a
Validate step naming a schema from the
[schema registry](pipeline-schemas.md) refuses one that does not match
with 400, and the message is rejected. A schema on the `message`
parameter checks the rest (`id`, `attributes` and the others): a message
that does not match it is rejected without a run, and the trigger's last
runs say why.

A message run never skips a step for its body. A skipped step could
otherwise end the run with a 2xx, and the message would be deleted
without being processed. So, in the pipeline and in the pipelines it
calls:

- **Over the limit** set to Bypass acts as Refuse.
- Set to Warn, the steps still run on a body over the limit, but a body
  a step leaves past the limit fails that step as under Refuse.

Nothing carries the run past a body a step could not take either. None
of these does:

- a step set to continue on error;
- a try whose catch goes on, returns or answers with a success;
- an **On error** that answers with a success.

Their steps run, then the run fails.

How the run ends decides what becomes of the message:

| The run answers | The message |
|---|---|
| 200 to 299 | is deleted from the queue |
| 400 to 499, except 401, 403, 408 and 429 | is rejected |
| anything else, or no answer | comes back later |
| 413: a step refused a body over the pipeline's **Body limit** | is rejected |
| no run: the message's attributes cannot be passed as the input `message` | is rejected |
| no run: the input `message` does not match the schema its parameter declares | is rejected |

A message that comes back waits the run's `Retry-After` when it gave one,
else the trigger's retry time, doubled on each delivery up to its cap.

A rejected message comes back too. It waits the trigger's retry time,
doubled and capped the same way, and a `Retry-After` in the run's answer
is not used for it. It never comes back sooner than a second. The queue's
own dead-letter settings move it once it has come back often enough. A
Camel source is the exception: it settles a reject itself, as the Camel
plugin's page says (RabbitMQ at once; a consumer that would read the
message again, such as a file consumer, after the same retry time).

A 401 or 403 retries: fix the credential, and the messages are still
there.

A Fail step's status is the answer, so a pipeline decides with a Fail
step: 422 to reject a message, 503 to try it again. A failed step's own
status is the answer too: a Validate step that refuses a body fails with
status 400, so the message is rejected. An On error answers in its place
when the pipeline has one.

A message can be delivered more than once (a run whose answer was lost,
an instance that stopped mid-run, a delete the queue refused), so make the
work safe to repeat.

As many messages coming back in a row as **Notify after** pause
the consumer and notify you. A message that is then deleted, or the queue
running empty once those messages were due back (its dead-letter settings
moved them on), ends the pause and the notice, unless the queue itself
cannot be read.

### Setting it up

Pick **New** › **New source trigger** on the Triggers tab, or **Source**
in a pipeline's Triggers, in the **Pipeline** panel of its flow. Its editor has a **Source**
section:

- **Source**: the installed plugins that offer a message source and
  that this installation's licensing covers. A saved source no longer
  installed, or no longer covered, stays picked with a warning.
- The source's own settings, one field each, named and described by the
  plugin. For Amazon SQS: the queue's URL, the region, the access key id,
  and the secret access key as a secret reference
  (`{{secret.NAME}}`). For Anypoint MQ: the broker's URL, the
  organization, the environment and the queue; its token comes from the
  tenant's auth profile for the broker. For Camel: the host, the
  source's name and whether the host pushes each message or the trigger
  polls for it; a Camel source is one trigger's at a time, and a
  second trigger on it fails with `source_busy` until the first stops. A setting may hold a tenant variable (`{{NAME}}`),
  read again each time the source is opened; Save checks the settings
  and shows what the source refuses under them.
- **Retry base** and **Retry cap**: how long a message that comes back
  waits, as the table above says. They are in milliseconds: 5000
  (5 seconds) and 900000 (15 minutes) by default.
- **Record the source's calls**: **Off**, **Polls with messages** or
  **Every call** ([Seeing the source's calls](#seeing-the-sources-calls)).

Under **Limits and failures** are **Messages at once**, **Messages per
poll**, the **Timeout** and the **Poll pause**; with **Wait after an empty
poll** and the **Message retry** above, they decide how the consumer reads
the queue and how long a message stays hidden.
[Polls, holds and pauses](#polls-holds-and-pauses) says what each does
and how they combine.

A source trigger has no other mode to switch to: a save that would make
it a schedule is refused. Source triggers can also be set up through the
[API](api.md) and the [MCP tools](mcp.md).

The Triggers tab lists a source trigger with its source, **Messages per
poll** when set ("10 per poll"), how many messages it works on at once,
and what it received, acked, retried and rejected. Received counts
deliveries, not distinct messages: a message that comes back after a
retry is counted each time it arrives. Expanded, the row also shows how
many polls the consumer made, how many came back empty, and when it last
polled. On the Executions tab with **Started by** set to
[**Trigger**](app:/pipelines?pipelines_tab=executions&pipelines_source=triggered)
each recorded run of a message is marked
**message**, with the message's id and delivery count in its tooltip.
Expanded, the row shows them and the verdict its recorded status gives:
**Acked**, **Retried** or **Rejected**. The pipeline's own executions
list in its flow marks the same runs, with the message and the verdict
under a picked one. How long a retried message waits, and whether the
queue took the verdict, are in the trigger's last runs.

In place of a last run, a source trigger's row on the Triggers tab says
how the consumer is doing, worst first:

| The row says | When |
|---|---|
| **Off** | the trigger is switched off |
| **Source failing** | the queue cannot be read: opens or receives failed in a row (hover for the last error) |
| **Paused** | as many messages came back in a row as **Notify after**: the polls are paused |
| **Retrying** | fewer messages than that came back in a row |
| **Waiting** | nothing was received yet |
| **Acking** | messages are being handled, with when the last one was received |

With the trigger on several instances, the row speaks for the one doing
worst. The tab follows the consumer as it works, without a refresh.

An idle consumer and a stopped one both receive nothing; **Last poll**
tells them apart. A consumer waiting on an empty queue polls at least
every 20 seconds or so (the poll's wait, its **Long poll wait**, plus
**Wait after an empty poll**), so its last poll stays recent; one whose last poll is old is not
polling.

### Seeing the source's calls

The consumer's own calls to the queue (its polls, its deletes, and the
calls that send a message back for a retry) are not runs of the pipeline,
and by default nothing of them is recorded: the counters above are all
there is. **Record the source's calls** records them as exchanges, made
as the trigger's client, its credentials masked as in a step's call:

| Setting | What is recorded | An idle trigger writes |
|---|---|---|
| **Off** (default) | nothing | nothing |
| **Polls with messages** | every poll that brought messages, every call that settles one, and every call that failed | nothing |
| **Every call** | every call, the empty polls too | one row per poll: at one poll every 20 seconds, about 4,320 a day |

Each recorded call is in the trigger's own trace, whose id is the
trigger's id. With recording on, the expanded row's
**Source calls** link opens the [**HTTP**](app:/monitor?monitor_tab=http)
tab of the Monitor filtered on that trace. A forward pipeline that matches
the queue's host runs on these calls as on any other, and its executions
are on the Executions tab.

The calls count towards the client's usage plan whatever this
setting says, and the setting takes effect when the source is next
opened, which a save does.

### Polls, holds and pauses

**Messages at once** is how many messages are worked on at the same time.
**Messages per poll** is how many one poll asks the queue for, at most
what the source brings in one go (10 for Amazon SQS). Left blank, a poll
asks for as many as there are free places, so every message it brings
starts at once. Set, a poll asks for that many whatever is free; what
cannot start at once waits on the instance and starts as a place frees,
in the order received, and the next poll waits until all of them have
started.

| Messages per poll | Messages at once | What happens |
|---|---|---|
| 10 | 1 | ten messages fetched together, worked on one at a time |
| 1 | 4 | one message per poll, four worked on at once (as when left blank) |
| 10 | 10 | ten messages fetched together, all worked on at once |

**Timeout** bounds one run. It is also part of how long a message stays
hidden from other consumers, its hold: the timeout once for each run the
message may have to wait behind, and 30 seconds to settle it, so the
timeout × (Messages per poll ÷ Messages at once, rounded up) + 30 seconds.
With a timeout of 60 seconds, the three rows above hold a message for
10 minutes 30 seconds, 1 minute 30 seconds and 1 minute 30 seconds. The
editor works out the hold as you type, and Save refuses one longer than
the source can keep a message hidden, naming both.

What a larger batch costs: each message is hidden longer. If the instance
that holds it stops without giving it back (a crash, a lost network), no
other consumer gets the message until its hold runs out.

Amazon SQS keeps that cost small. When the hold above is longer than a
minute, a message is fetched hidden for one minute only, and the instance
renews that minute every 20 seconds while the message waits and while
its run lasts, never past the hold worked out above. The messages of an
instance that stops come back to the queue within a minute. Anypoint MQ
messages are hidden for the whole hold from the start. A trigger that
is switched off or stops normally gives its waiting messages back at once,
and so does one whose **Messages at once** or share of the instances goes
down, or whose **Timeout** goes up, while messages wait.

What it gains: fewer receive calls while the queue is busy when few
messages run at once. Left blank, a poll asks only for the places free at
that moment, so with **Messages at once** at 1 every message takes a
receive of its own; 10 per poll makes that one receive per ten. That
matters where the queue bills per request, as SQS does. With many
messages at once a blank poll already asks for many, and a batch saves
little. Deletes and returns that finish together go to the queue in one
call, up to 10 at a time. While the queue is idle
there is no difference: an idle consumer makes one long poll at a time
whatever the batch, waiting up to its **Long poll wait** for a message.

A poll reads at most so much of the queue's answer: 16 MiB for Amazon
SQS, and room for one of the largest messages, about 30 MiB, for
Anypoint MQ. A poll whose messages together are larger fails, and the
queue keeps them hidden for their hold. From then on the trigger asks
for half as many messages a poll, down to one, so those messages come
back after their hold in polls small enough to read; every ten polls
that bring messages raise it by one again, back to **Messages per
poll**. With that field blank, it rises until it reaches what the source
brings in one go (10 for Amazon SQS), and from then on a poll asks for
the free places again. The trigger's row shows the failed poll as its
last error.

Four settings wait, and each waits for something else:

| Setting | What it waits for |
|---|---|
| **Message retry** (base and cap) | when a message whose run failed, or that was rejected, comes back from the queue |
| **Poll pause** (base and cap) | how long polling stops after failed polls, or after **Notify after** messages in a row came back; doubles each time up to its cap. Messages already waiting on the instance still run |
| **Wait after an empty poll** | a pause after a poll that brought nothing, on top of the poll's own wait for a first message |
| **Long poll wait** | how long one poll waits for a first message before it answers empty |

**Long poll wait** is in seconds, at most the source's own longest: 20
seconds for each source the proxy ships; Save refuses a longer one,
naming the source's longest. Left blank, a poll waits that longest, which keeps an idle
trigger to about three polls a minute. A shorter wait answers an empty
poll sooner, so an idle trigger polls more often: worth it only where a
poll that waits holds something up, since each poll is a call to the
queue, which a queue may bill. A source that counts whole seconds
rounds the wait down.

## Import, export and releases

Triggers are exported with the pipelines and clients they name, by
name, and they travel with a release's pipelines. The environments a
trigger runs in travel by name too: a new trigger arrives in the
environments of the same names here, without those this tenant does not
have, and an existing one keeps where it runs. A trigger that an
import or a release creates always arrives switched off, so that two
environments reading the same queue do not both start consuming. A
trigger that already exists keeps whether it is on. One that exists under
the same name but as the other kind, a schedule where the file holds a
source trigger or the other way round, is left as it is: an import
counts it as failed and says why, and a release with one is not
activated: Activate names the trigger and changes nothing. Rename or
delete it to take the file's.

A pipeline's file lists its triggers, with an empty list when it has
none. An import under **Update existing** keeps a trigger of the
target's pipeline that the file does not list; under **Overwrite all**
it removes it, whether it is on or off, and the preview names it first
(see [Create, skip or update](import-export.md#choosing-an-import-mode)).
A trigger the file lists under another of its pipelines moves to that
pipeline and is not removed. A release's import and activation remove
none.
