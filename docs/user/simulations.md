---
title: Simulations
section: Testing
order: 26
summary: Send saved requests at a steady rate, answer the calls they lead to with mocks or allowed systems, and see how it went.
verified: "0.9.0"
---

A simulation sends requests you have
[saved in Replay](tests.md#saved-requests) at a steady rate, and says what
answers them and every call they lead to: mocks, or real systems that a tenant
admin has allowed. Use it to see how a pipeline or a site holds up under a
load you choose, without the load reaching a system you did not choose.

The [**Simulations**](app:/tests?tests_tab=simulations) tab lists them. It is
there once a tenant admin turns on **Simulator** under the tenant's
[Features](tenant-settings.md#features), for the roles that may replay a
request: tenant admin and developer. Turning **Simulator** off hides the
simulations, stops the ones that run and deletes nothing.

The list shows each simulation's environment, how much it sends, how long it
runs and how its last run went. **Search** finds one by its name. **Copy** in a
row's menu saves a copy, such as "Peak hour (copy)", and opens it.

## Setting up a simulation

Choose **New simulation**, or a simulation's name. The page is saved with
**Save**; **Start** saves nothing, so save your changes first. When someone else
has saved it after you opened it, neither goes ahead: the page says so and
shows, or offers to load, what is saved now.

| Setting                  | What it does                                                        |
|--------------------------|---------------------------------------------------------------------|
| **Runs for**             | How long the run sends, in minutes: 24 hours at most                 |
| **Environment**          | Whose variables and pinned versions the run uses. **Saved** unless you choose another. Live is never offered |
| **Stops by itself when** | The run ends when more than this share of the last ten seconds' requests failed, counted from 20 requests |

### What is sent

Each row sends one saved request at its own rate, such as 120 a minute.
**Volume** multiplies the rate: 10 sends ten times as much, 0.5 half as much
and 0 nothing, so a row can be left out without removing it. Under the rows
stands how many requests that makes in all.

**Prepared by** runs a private pipeline on each request before it is sent, to
give every one a new order number for example. While the tenant masks anything,
only someone who may see unmasked values can start a simulation that uses one.

Requests go out at their planned times and never wait for earlier answers. The
list shows a saved request's method and host. The rest of its URL is left out,
because it can hold credentials.

### What answers

The rules under **What answers** decide what answers a call. That goes for the
requests you send and for every call they lead to, such as a pipeline's
Request step. The first rule that matches decides, so the order matters; move a
rule with its arrows. A rule matches a host, or any host, and may have
conditions on the request, but none on the body: the rule is chosen before the
body is read.

- **Mock** answers with the [mocks](mocks.md) you choose. A mock that is
  switched **off** can be chosen too, and then answers simulations alone. One
  that is **on** goes on answering ordinary traffic as well.
- **Real system** lets the call through, if the host is one a tenant admin has
  [allowed](#allowed-hosts). **Prepared by** runs a private pipeline on each call
  just before it goes out. A request that may change something (any method but
  GET, HEAD, OPTIONS and TRACE) fails until you tick **Let requests that change
  something through**.

**Everything else** says what happens to a call no rule matches: the mocks you
choose there, or nothing. A call nothing answers fails and is counted. It is
never passed on.

The page warns when a request you send has no rule for its own host, and when a
**Real system** rule names a host that is not allowed.

### Steps that reach outside

A step that puts a message on a queue, runs a command or starts a Camel route
does not go through the proxy, so no answer rule sees it. Such a step fails in a
simulation, unless you tick it here. The table lists those of the pipelines the
chosen environment runs, in the versions it runs.

## A run

**Start** opens the run's page, which follows it second by second. One run of a
simulation goes at a time. **Stop** ends it at once: nothing more is sent, and
the requests that wait for an answer are cut off.

- **Time**, **Sent** and **Rate** say how far it has come. **Pace** says whether
  the requests leave at their planned times. When it is **Behind**, the proxy
  could not send as fast as planned.
- The chart shows what was sent over time, with the failures at the bottom of
  each bar.
- **What was sent** has a row for each saved request. Open it for the calls its
  requests led to. **Requests** opens the monitor on the run's requests with the
  row's method and host, so those of another row can be among them. A request has failed when it got no answer or a status of 400
  or more.
- **What answered** has a row for each rule, and says when a host's highest rate
  held calls back.

The slowest 5% is the time that 95 of 100 requests were faster than. The times
are rounded up, by a fifth at most.

A run ends by itself when its time is out, when too many requests fail, or when
the simulator is turned off. The page then says why. Its setup and
result are kept with the simulation, under **Runs**, until the simulation is
deleted.

The requests are recorded like any others and marked **Simulated**.
**Show in the monitor** lists the run's. They are left out of alerts, clients'
usage and usage plans.

When the recorder cannot keep up, it holds connections back, and the page says
for how long. Response times from then are longer than the systems' own.

## Allowed hosts

No simulation can reach a real system until a tenant admin allows it on the
tenant's [**Simulator**](app:/tenants/{tenant}?tenants_tab=simulator) page. A
host is an exact one (`orders.example.com`) or every host below a domain
(`*.example.com`). When several cover a host, the narrowest decides.

**Highest rate** is optional: the most calls a second that all of the tenant's
runs together may send to it. A call over it is held back until there is room,
for 30 seconds at most, and then fails. A change takes effect at once, also for
a run that is going.
