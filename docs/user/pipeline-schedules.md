---
title: Pipeline schedules
section: Traffic control
order: 12
summary: Run a pipeline on its own, on a cron expression, at an interval, or continuously as a queue consumer that long-polls for messages, with each run recorded as an exchange.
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
pipeline's name opens its flow. An enabled cron schedule also shows its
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
    This is the mode for a queue consumer.
- **Parallel runs**: how many runs may be in flight at once. In
  continuous mode, the number of consumer loops.
- **When a run is due while one is running** (cron and interval): skip it,
  run it once the current run ends, or start it anyway while fewer than
  the parallel runs are in flight.
- **Placement** (continuous): keep every loop on one instance, or spread
  the loops over the instances.
- **Timeout**: how long a run may take. A consumer's timeout must cover
  its long poll and the work on what it brought. A scheduled run is held
  to this timeout, not to the pipeline's own deadline.
- **Record runs**: whether runs and the calls they make are recorded.
  Turn it off for a busy schedule once it works: an idle consumer polls
  thousands of times a day.
- **Wait after an empty run** (continuous), **backoff** and **notify
  after**: after a failed run the next waits longer each time, up to the
  backoff's cap, and after the set number of failures in a row the
  tenant gets a notification, cleared by the next run that is done or
  empty.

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

## Import, export and releases

Schedules are exported with the pipelines and proxy users they name, by
name, and they travel with a release's pipelines. A schedule that an
import or a release creates always arrives switched off, so that two
environments reading the same queue do not both start consuming. A
schedule that already exists keeps whether it is on.
