---
title: Comparing a request with a pipeline
section: Testing
order: 23
summary: Run a request that another platform has handled through a pipeline, with the recorded backend answers, and see what the pipeline does differently.
verified: "0.9.0"
---

When you rebuild an integration as a pipeline, the traffic the old
platform already handled shows what the pipeline has to do. This page
explains how to take one such request, run it through the pipeline and
read what differs, in the answer to the client and in the calls to the
backends. The backends are not called: their recorded answers are used.

## What has to be recorded

Both sides of the old platform's work have to pass through the proxy:

- the request that came in, through a [reverse site](reverse-proxy.md);
- the backend calls made for it, through the forward proxy.

The proxy has to know that they belong together. Name the header that the
old platform passes on to its backends as the tenant's **Correlation
header** ([correlation IDs](recording.md#correlation-ids)). Without one,
the calls are found by their `traceparent`. An exchange recorded before
the header was named has no correlation ID.

If the old platform makes calls in parallel, it can number them in a
request header, `Alternera-Migration-Seq`: `1`, `2`, and `2.1` for a call
that was made while call `2` was being served. The numbers give the calls
an order, and leave the calls of an API behind another API out of the
comparison.

## Comparing

1. Find the request on the monitor's
   [**HTTP**](app:/monitor?monitor_tab=http) tab or in
   [**Search**](app:/search), and open its **Actions** menu.
2. Choose **Compare with a pipeline**. A [Workbench](workbench.md) tab
   opens. The menu has it on requests that came in through a reverse
   site, for those who may edit pipelines.
3. Choose the pipeline under **New pipeline**. Those whose conditions
   match the request are listed first. When only one matches, it is
   chosen and run at once.
4. Read the result. The name of a step opens the pipeline on that step.
5. Change the pipeline, save it, and press **Run again**.

A request has one tab, whichever pipeline you compare it with.

## How the pipeline runs

The pipeline runs alone, as it was last saved. It does not have to be
enabled, and its host is not checked, since the new integration usually
has another host than the old one. Its conditions do apply: a pipeline
that does not match the request is not run, and the tab names the
condition that stopped it.

Nothing leaves the proxy. Stores start empty and what the pipeline writes
to them is thrown away, no token is fetched, and the run is not recorded.

Each call a Request step makes gets the answer of a recorded call:

1. the one with the same method, URL and body;
2. else the most similar one to the same method, host and path;
3. else none. The step fails, because the old platform never asked for
   it and there is no answer to give.

A recorded call that failed, or timed out, fails the step in the same way,
and the step's retry gets the next recorded call.

Only HTTP calls can be answered this way. A step that puts a message on a
queue, runs a command or calls a Camel route is not run and counts as
failed, and the tab says so: what comes after such a step says little.

## Reading the result

The labels at the top sum it up: whether the answer is the same, and how
many backend calls are the same, different, missing or extra.

**Answer to the client** compares the status, the headers and the body. A
JSON body is compared field by field. When the status differs, the rest is
not compared.

**Backend calls** lists the calls in the old platform's order. Click a
row's arrow for its differences and for what each side sent.

| Result | Meaning |
|---|---|
| **Same request** | Both sent the same. |
| **Body differs**, **Differs** | Both made the call, but sent something different. |
| **Missing** | Only the old platform made the call. |
| **Extra** | Only the pipeline made the call. |
| **Not fully compared** | A part could not be read, so it may differ. |

**Order differs** appears when the pipeline makes the same calls in
another order. Calls that the old platform made at the same time have no
order to keep.

Headers that differ between any two platforms, such as `traceparent`, are
left out. So that a field that changes every time does not count, add it
to the tenant's [ignore rules](staleness.md#accepting-and-ignoring): it is
then listed as **Ignored**.

A value that was redacted when it was recorded cannot be compared, and
neither can a secret, which the run does not read. Values on the tenant's
masking list are compared, but shown masked to everyone, administrators
included. To see such a value, open the recorded request or backend call
itself and press the eye beside it, if you may. A secret in a parameter or
header that is not on the list is shown as it is, so add its name to the
list.

## Comparing many requests

One request shows what to fix. Many show whether the pipeline is ready to
take over.

1. Compare one request with the pipeline, as above.
2. Press **Compare more requests**. A second tab opens and runs the newest
   recorded requests to the same host that match the pipeline's
   conditions.
3. Choose under **Requests** how many to run: the newest 20, 100 or 500.

**What differs** lists each difference once, however many requests have
it, with one example of the values and how many requests it was found in.
Click a row's arrow for the requests. A field that differs in every
request is often a time or a number that is new each time: add it to the
tenant's [ignore rules](staleness.md#accepting-and-ignoring).

**Requests** lists each request with its result. Click one to compare it
in its own tab.

The result is not stored. **Run again** reads the pipeline and the newest
requests again.

## When a request is not compared

- **More than one recorded request has this correlation id.** The backend
  calls cannot be told apart.
- **Backend calls may still arrive.** The request, or a call made for it,
  is less than 30 seconds old. Wait, and press **Run again**.
- **The request body was not kept whole.** A body that was cut when it was
  recorded cannot be sent through the pipeline
  ([recording](recording.md)).

## Asking the assistant

The assistant can run the same comparison. On a recorded request, ask for
example "Is Create order (new) ready to take over these requests?". It takes
up to 100 requests at a time, and needs to be allowed to read recorded
traffic. Agents and scripts reach it as the
`compare_traffic_with_pipeline` tool ([MCP](mcp.md)).
