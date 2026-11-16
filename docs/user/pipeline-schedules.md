---
title: Pipeline schedules
section: Traffic control
order: 12
summary: Run a pipeline on its own, on a cron expression, at an interval, continuously as a queue consumer that long-polls for messages, or once per message of a queue, with each run recorded as an exchange.
licensed: pipeline_schedules
verified: "0.1.0"
---

A pipeline normally runs when a request reaches it, or when another
pipeline calls it. A schedule runs a pipeline on its own: at set times,
at a fixed interval, or over and over as a consumer of a message queue.
The schedules are on the [**Schedules**](app:/pipelines?pipelines_tab=schedules)
tab of the Pipelines page.

## What a run is

A run calls the schedule's pipeline the way a Call step does: the
pipeline's Before, its own Implementation steps and its After run, with
the schedule's inputs as the pipeline's call inputs. The pipeline's
upstream is never contacted, whatever its host, and a private pipeline
runs like any other. What the pipeline returns (a Return step's value, or
what its last step made) is the run's answer.

A failure no Try caught goes to the pipeline's **On error**, as it would
for a request the pipeline matched, and what On error answers is the
run's answer. `error.step_id` names the step that failed, as it does for
a request, so an On error written for traffic answers the same way. When
On error does not answer, the run fails and answers 502.

Each run is an exchange on the forward side, made as the schedule's proxy
user and recorded under `http://schedules.alternera/<schedule name>`. The
calls the pipeline's Request steps make are exchanges of their own, under
the run's exchange and in its trace, so the Monitor shows a run and
everything it did together.

A run ends one of three ways:

- **Done**: the pipeline answered.
- **Empty**: the pipeline returned nothing. A queue consumer returns
  nothing when its poll brought no message.
- **Failed**: the pipeline failed, a required input had no value, the run
  took longer than its timeout, or the pipeline is disabled or gone.

## The Schedules tab

The list shows each schedule's pipeline, its timing, whether it is on,
its last run and its counts of runs done, empty, failed and skipped. The
pipeline's name opens it in the Workbench. Changing a schedule's mode to
or from **Consume** starts its counts and last runs afresh: a loop's runs
and a queue's messages are not counted together. A change between the
other modes keeps them. An enabled cron schedule also shows its
next run, where schedules are licensed. Every time on the tab, the next
run and the time of each past run, is in your own time zone (set in your
user settings), whatever zone the schedule's cron is read in; the
**Last run** and **When** headings name that zone. A
schedule's last runs, with the error of each failed one, are kept even
when its runs are not recorded. **Run now** starts one run at once.

A schedule starts switched off. Switching it on starts it on one of the
proxy's instances within a few seconds.

A run's pipeline executions are on the
[**Scheduled**](app:/pipelines?pipelines_tab=executions&pipelines_source=scheduled)
sub-tab of the Executions tab, apart from those of traffic.

## Schedules in the flow

A pipeline's flow lists the schedules that run it under its Pipeline
sheet, each with its timing, whether it is on, its last run and, for an
enabled cron schedule, its next run in your time zone; a name
opens the schedule in the Workbench. **Add schedule** opens a new
schedule with the pipeline already picked. The list is shown where
schedules are licensed, or where the pipeline has some.

## Editing a schedule

- **Pipeline**: the pipeline each run calls.
- **Run as**: the proxy user the run's exchange is made as. It must be
  active and allowed to be acted as by pipelines. It decides whose
  exchange the run is in the Monitor and whose usage it counts as. A
  Request step in the pipeline still names its own proxy user, and that
  user's mocks and spies are the ones its calls meet.
- **Inputs**: a value for each of the pipeline's call inputs. A value may
  hold tenant variables (`{{NAME}}`) and secrets (`{{secret.NAME}}`),
  filled in at each run.
- **Mode**:
  - **Cron**: at the times of a cron expression, five fields (minute,
    hour, day, month, weekday) or six with seconds first, in the time
    zone you pick from the same list as in your user settings. A new
    schedule starts in your own time zone. Under the cron the editor
    lists its next three runs in your time zone, and names the schedule's
    zone when its clock reads them differently; a cron that never fires,
    or one that is not valid, says so there. A time that does not exist on the day the
    clocks go forward is skipped; one that occurs twice when they go back
    runs once.
  - **Interval**: every so many seconds, counted from one run's start to
    the next.
  - **Continuous**: the next run starts as soon as the last one ends.
    This is the mode for a queue consumer whose pipeline reads the queue
    itself.
  - **Consume**: one run for each message of a queue the schedule reads
    for you ([Consume mode](#consume-mode)).
- **Parallel runs**: how many runs may be in flight at once. In
  continuous mode, the number of consumer loops; in consume mode,
  **Messages at once**.
- **When a run is due while one is running** (cron and interval): skip it,
  run it once the current run ends, or start it anyway while fewer than
  the parallel runs are in flight.
- **Placement** (continuous and consume): keep every loop on one
  instance, or spread the loops over the instances.
- **Timeout**: how long a run may take. A consumer's timeout must cover
  its long poll and the work on what it brought. A scheduled run is held
  to this timeout, not to the pipeline's own deadline. In consume mode a
  message stays hidden from other consumers for the timeout and 30
  seconds more, or longer with **Messages per poll** set
  ([Polls, holds and pauses](#polls-holds-and-pauses)).
- **Record runs**: whether runs and the calls they make are recorded.
  Turn it off for a busy schedule once it works: an idle consumer polls
  thousands of times a day. A consumer's own calls to its queue are a
  separate setting, **Record the source's calls**
  ([Seeing the source's calls](#seeing-the-sources-calls)).
- **Wait after an empty run** (continuous), **backoff** and **notify
  after**: after a failed run the next waits longer each time, up to the
  backoff's cap, and after the set number of failures in a row the
  tenant gets a notification, cleared by the next run that is done or
  empty. In consume mode they are **Wait after an empty poll**, **Poll
  pause** and **Notify after this many failed polls or retried messages
  in a row** ([Consume mode](#consume-mode)).

A tenant may have at most **Scheduled runs in flight**, set on the
[**Pipeline schedules**](app:/tenants/{tenant}?tenants_tab=performance)
card of the tenant's **Performance** page
([tenant settings](tenant-settings.md#pipeline-schedules)), scheduled runs in flight: the parallel runs of all its schedules that are
on, added up. Saving or switching on a schedule that goes past it is
refused.

## One instance or many

With more than one proxy instance, a schedule set to one instance never
runs on two at once. If that instance stops normally, another takes over
as soon as its runs in flight have ended; if it is lost, the next waits
the schedule's timeout first, so a
run still in flight on the lost one has ended. A run that falls due while
no instance runs the schedule is not made up later.

A spread consumer runs some of its loops on each instance. Use it for a
queue that locks a message while a consumer works on it, so two loops
never take the same one.

## A queue consumer

A queue that is read over HTTP with a long poll (the request waits at
the queue until a message arrives, or a time runs out) is consumed with a
continuous schedule and a pipeline like this:

1. A Request step asks the queue for messages, waiting up to its long-poll
   time.
2. A For each step goes over the messages, does the work on each, and
   acknowledges each one that worked with another Request step.
3. A Return step returns nothing when there were no messages.

A message whose work fails is not acknowledged: the queue delivers it
again once its lock runs out, and the queue's own dead-letter settings
decide when to give up on it. Let the run end well anyway, so one bad
message does not slow the consumer down for every other message.

For Anypoint MQ, an [Anypoint MQ](plugin-anypoint_mq.md#consuming-a-queue)
step does the asking, the acknowledging and the empty return itself: its
consume operation ends the run with nothing when no message comes. An
[Amazon SQS](plugin-sqs.md#consuming-a-queue) step does the same for an
SQS queue with its receive operation, and a Delete step in place of the
acknowledgement.

## Consume mode

A consume schedule reads a queue for you. It names a message source, a
queue plugin that offers one, with that source's settings, and runs the
pipeline once for each message that arrives, up to its parallel runs at
once. The pipeline holds only the work: no receive, no For each, no
acknowledgement. An [Amazon SQS](plugin-sqs.md#as-a-schedules-source)
queue and an [Anypoint MQ](plugin-anypoint_mq.md#as-a-schedules-source)
queue are such sources, and so is a RabbitMQ queue a Camel host's route
consumes, where the installation runs Camel hosts (the Camel plugin's
page says how).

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

How the run ends decides what becomes of the message:

| The run answers | The message |
|---|---|
| 200 to 299 | is deleted from the queue |
| 400 to 499, except 401, 403, 408 and 429 | is rejected |
| anything else, or no answer | comes back later |
| 413: a step refused a body over the pipeline's **Body limit** | is rejected |
| no run: the message's attributes cannot be passed as the input `message` | is rejected |

A message that comes back waits the run's `Retry-After` when it gave one,
else the schedule's retry time, doubled on each delivery up to its cap. A
rejected message comes back too, after the retry time alone and never
sooner than a second, and the queue's own dead-letter settings move it
once it has come back often enough. A 401 or 403 retries: fix the
credential, and the messages are still there. A Fail step's status is the
answer, so a pipeline decides with a Fail step: 422 to reject a message,
503 to try it again. A failed step's own status reaches the answer only
through On error: a Validate step that refuses a body fails with status
400, which an On error answering with `${error.status}` passes on, so the
message is rejected; without that it fails as 502 and comes back.

A message can be delivered more than once (a run whose answer was lost,
an instance that stopped mid-run, a delete the queue refused), so make the
work safe to repeat.

As many messages coming back in a row as **Notify after** pause
the consumer and notify you. A message that is then deleted, or the queue
running empty once those messages were due back (its dead-letter settings
moved them on), ends the pause and the notice, unless the queue itself
cannot be read.

### Setting it up

Pick **Consume** as the mode in the schedule's editor. A **Source**
section appears:

- **Source**: the installed plugins that offer a message source and
  that this installation's licensing covers. A saved source no longer
  installed, or no longer covered, stays picked with a warning.
- The source's own settings, one field each, named and described by the
  plugin. For Amazon SQS: the queue's URL, the region, the access key id,
  and the secret access key as a secret reference
  (`{{secret.NAME}}`). For Anypoint MQ: the broker's URL, the
  organization, the environment and the queue; its token comes from the
  tenant's auth profile for the broker. For Camel: the host and the
  source's name; a Camel source is one schedule's at a time, and a
  second schedule on it fails with `source_busy` until the first stops. A setting may hold a tenant variable (`{{NAME}}`),
  read again each time the source is opened; Save checks the settings
  and shows what the source refuses under them.
- **Retry base** and **Retry cap**: how long a message that comes back
  waits, as the table above says.
- **Record the source's calls**: **Off**, **Polls with messages** or
  **Every call** ([Seeing the source's calls](#seeing-the-sources-calls)).

Under **Limits and failures** are **Messages at once**, **Messages per
poll**, the **Timeout** and the **Poll pause**; with **Wait after an empty
poll** and the **Message retry** above, they decide how the consumer reads
the queue and how long a message stays hidden.
[Polls, holds and pauses](#polls-holds-and-pauses) says what each does
and how they combine.

Switching a consume schedule to another mode drops its source and its
settings on Save. Consume schedules can also be set up through the
[API](api.md) and the [MCP tools](mcp.md).

The Schedules tab lists a consume schedule with its source, **Messages per
poll** when set ("10 per poll"), how many messages it works on at once,
and what it received, acked, retried and rejected. Received counts
deliveries, not distinct messages: a message that comes back after a
retry is counted each time it arrives. Expanded, the row also shows how
many polls the consumer made, how many came back empty, and when it last
polled. On the
[**Scheduled**](app:/pipelines?pipelines_tab=executions&pipelines_source=scheduled)
sub-tab of Executions each recorded run of a message is marked
**message**, with the message's id and delivery count in its tooltip.
Expanded, the row shows them and the verdict its recorded status gives:
**Acked**, **Retried** or **Rejected**. The pipeline's own executions
list in its flow marks the same runs, with the message and the verdict
under a picked one. How long a retried message waits, and whether the
queue took the verdict, are in the schedule's last runs.

In place of a last run, a consume schedule's row on the Schedules tab says
how the consumer is doing, worst first:

| The row says | When |
|---|---|
| **Off** | the schedule is switched off |
| **Source failing** | the queue cannot be read: opens or receives failed in a row (hover for the last error) |
| **Paused** | as many messages came back in a row as **Notify after failures**: the polls are paused |
| **Retrying** | fewer messages than that came back in a row |
| **Waiting** | nothing was received yet |
| **Acking** | messages are being handled, with when the last one was received |

With the schedule on several instances, the row speaks for the one doing
worst. The tab follows the consumer as it works, without a refresh.

An idle consumer and a stopped one both receive nothing; **Last poll**
tells them apart. A consumer waiting on an empty queue polls at least
every 20 seconds or so (the poll's wait, plus **Wait after an empty
poll**), so its last poll stays recent; one whose last poll is old is not
polling.

### Seeing the source's calls

The consumer's own calls to the queue (its polls, its deletes, and the
calls that send a message back for a retry) are not runs of the pipeline,
and by default nothing of them is recorded: the counters above are all
there is. **Record the source's calls** records them as exchanges, made
as the schedule's proxy user, its credentials masked as in a step's call:

| Setting | What is recorded | An idle schedule writes |
|---|---|---|
| **Off** (default) | nothing | nothing |
| **Polls with messages** | every poll that brought messages, every call that settles one, and every call that failed | nothing |
| **Every call** | every call, the empty polls too | one row per poll: at one poll every 20 seconds, about 4,320 a day |

Each recorded call is in the schedule's own trace, whose id is the
schedule's id. With recording on, the expanded row's
**Source calls** link opens the [**HTTP**](app:/monitor?monitor_tab=http)
tab of the Monitor filtered on that trace. A forward pipeline that matches
the queue's host runs on these calls as on any other, and its executions
are on the Executions tab.

The calls count towards the proxy user's usage plan whatever this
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
messages are hidden for the whole hold from the start. A schedule that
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
whatever the batch, waiting up to 20 seconds for a message.

A poll reads at most so much of the queue's answer: 16 MiB for Amazon
SQS, and room for one of the largest messages, about 30 MiB, for
Anypoint MQ. A poll whose messages together are larger fails, and the
queue keeps them hidden for their hold. From then on the schedule asks
for half as many messages a poll, down to one, so those messages come
back after their hold in polls small enough to read; every ten polls
that bring messages raise it by one again, back to **Messages per
poll**. The
schedule's row shows the failed poll as its last error.

Three settings wait, and each waits for something else:

| Setting | What it waits for |
|---|---|
| **Message retry** (base and cap) | when a message whose run failed, or that was rejected, comes back from the queue |
| **Poll pause** (base and cap) | how long polling stops after failed polls, or after **Notify after** messages in a row came back; doubles each time up to its cap. Messages already waiting on the instance still run |
| **Wait after an empty poll** | a pause after a poll that brought nothing, on top of the poll's own wait for a first message |

## Import, export and releases

Schedules are exported with the pipelines and proxy users they name, by
name, and they travel with a release's pipelines. A schedule that an
import or a release creates always arrives switched off, so that two
environments reading the same queue do not both start consuming. A
schedule that already exists keeps whether it is on.
