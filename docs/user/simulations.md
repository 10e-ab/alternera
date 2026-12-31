---
title: Simulations
section: Testing
order: 26
summary: Send saved requests at a steady rate or play recorded traffic again, answer the calls they lead to with mocks, recorded answers or allowed systems, and see how it went.
verified: "0.9.0"
---

A simulation sends requests you have
[saved in Replay](tests.md#saved-requests) at a steady rate, or plays a
[window of recorded traffic](#a-recorded-window) again, and says what
answers them and every call they lead to: mocks, the recorded answers, or real
systems that a tenant admin has allowed. Use it to see how a pipeline or a site
holds up under a load you choose, without the load reaching a system you did
not choose.

A request to send can be picked [from recorded traffic](#from-recorded-traffic)
on the simulation's own page. To change it before it is saved, open the recorded
one, choose **Replay** in its details and then **Save request**
([Replaying an exchange](replay.md#saving-a-request)).

The [**Simulations**](app:/tests?tests_tab=simulations) tab lists them. It is
there once a tenant admin turns on **Simulator** under the tenant's
[Features](tenant-settings.md#features), for the roles that may replay a
request: tenant admin and developer. Turning **Simulator** off hides the
simulations, stops the ones that run and deletes nothing.

The list shows each simulation's environment, how much it sends, how long it
runs and how its last run went, and the recorded window of one that has one.
**Watch** opens a run that is going, and **Last run** the latest one, with a
badge that says how many of its requests failed. **Search** finds one by its
name. A row's menu has **Open**, **Copy** and **Delete**; deleting a simulation
deletes its runs. **Copy** saves a copy, such as
"Peak hour (copy)", and opens it. A copy takes the rows, the rules and how a
window is played, not the window: copy the window again on the copy's page.

## Setting up a simulation

Choose **New simulation**, or a simulation's name. Its page has two sections in
the left menu: **Setup**, described here, and **Runs**, which lists
[its runs](#a-run). Under them the **Summary** says what a run of the setup would
do, as you edit it: how long it runs, how much it sends, what answers and how
many warnings there are. Choose a part's name to go to it.

The setup is saved with **Save** at the foot of the page, where **Discard** takes
back what you have not saved. Looking at **Runs** keeps it. **Start** is offered
once the page is saved. While a run goes, the page says so and has **Watch the
run** in its place. When someone else has saved
the simulation after you opened it, neither goes ahead: the page says so and
shows, or offers to load, what is saved now.

| Setting                  | What it does                                                        |
|--------------------------|---------------------------------------------------------------------|
| **Runs for**             | How long the run sends, in minutes: 10 unless you change it, and 24 hours at most. Not used by a run that plays a recorded window |
| **Environment**          | Whose variables and pinned versions the run uses. **Saved** unless you choose another. Live is never offered |
| **Stops by itself when** | The run ends when more than this share of the last ten seconds' requests failed: 50 % unless you change it. A run that sends fewer than 20 requests in ten seconds is judged by its last 20 requests |

### A recorded window

A simulation can play traffic that was recorded: the requests clients made in
a window of time, as far apart as they came. Save the simulation, give **From**
and **To** under **Recorded window** and choose **Copy the window**. The window
must have ended and is 24 hours at most. The page follows the copy and says
when it is ready: how many requests from clients the window holds, and how many
calls they led to.

The simulation keeps a copy of its own, which goes when recordings of its age
do: once the window is older than the tenant's retention of HTTP exchanges.
One window is copied at a time, and a window that does not fit in the tenant's
[storage limit](storage-and-retention.md#storage-limits) is not copied. Requests that a simulation's run made are never
copied. **Choose another window** replaces the copy, and **Remove the window**
deletes it. Neither can be done while the simulation runs.

| Setting            | What it does                                                           |
|--------------------|------------------------------------------------------------------------|
| **Playback speed** | How many times faster than recorded the window is played. 2 plays an hour in 30 minutes, 0.5 in two hours |
| **Repeat**         | How many times the window is played, one pass after the other          |

A run that plays the window lasts as long as that takes, a day at most, and
**Runs for** is not used. A simulation whose window sends nothing, because
every Volume under it is 0, runs as one without a window.

Some recorded requests cannot be sent as they are, and the page counts them
under the lists:

- A request with **redacted values** is sent only by a row with a pipeline,
  which is to write a test value where the redacted one was. The page lists the
  redacted fields.
- A request whose **body was recorded only in part**, or not at all, is left
  out.
- A request that **opened a WebSocket** is left out.

### What is sent

With a recorded window, the first table says which of its requests are sent.
Only requests that clients made are sent. The calls they led to happen again
when the request runs.

A row matches recorded requests by host and conditions, as an answer rule
does, and the first row that matches a request decides; move a row with its
arrows. **Everything else** takes the requests no row matches.

- **Volume** says how many times each of the row's requests is sent. At 2
  every request goes twice, and at 3.5 every request goes three times and
  every other one a fourth time. At 0.5 every other request goes once, and at
  0 none goes. The copies are spread evenly over the time until the next
  recorded request.
- **Prepared by** runs a private pipeline on each request just before it is
  sent, to give it a new order number or today's date for example. Its After
  section runs on the answer
  ([Requests that depend on each other](#requests-that-depend-on-each-other)).
- **Recorded** and **To send** say how many requests of the window the row
  takes, and how many one pass sends at its Volume.

Under **Saved requests at a steady rate**, a simulation can send saved
requests as well, with or without a window. **Add saved request** adds a row for
one; the same request can be added more than once.

- **Rate** is how many are sent a second, a minute or an hour, at even
  intervals. It is above 0 and at most 100,000, and a run sends 1,000 requests a
  second at most.
- **Volume** multiplies the rate: set every Volume to 2 to try twice the load,
  or one to 0 to leave a request out. The line under the table says what the
  rows send together.
- A saved request is sent through the door it was recorded at. An instance that
  does not serve that door cannot send it, and the row says so.

### From recorded traffic

**Add saved request** has a second tab, **From recorded traffic**: the requests
clients made in the last hour, day or week, found by host or path. Requests with
the same method, host and path are listed once, with the latest answer and how
many there were. What simulations sent and what pipelines called is left out.

**Choose** one, name it and press **Save and add**. It is saved with its headers
and body as recorded, the credentials in them too, and is listed under
[Saved requests](tests.md#saved-requests) from then on. A request whose body was
not recorded, or only in part, cannot be saved. The tab is there when **Tests** is
turned on in the tenant's features.

### Requests that depend on each other

A client creates an order and then reads it. In a run the read must ask for
the order the run created, not the recorded one. The pipeline under
**Prepared by** does both halves, with two helpers of a
[Script](plugin-script.md) step:

```lua
-- After, on the answer to the create
remember("order", recorded.res.json.id, res.json and res.json.id)

-- Before, on the read
return "/orders/" .. recall("order", req.path_params.id)
```

In a run the pipeline's After section runs too, on the answer that came
back. There `res` is that answer and `recorded.res` the answer that was
recorded for the request: its `status`, `headers`, `body`, and `json` when
the body is JSON of at most 256 KB. `remember(name, recorded, value)` keeps
the new value under a name of your choice and the recorded value.
`recall(name, recorded)` in a later request gives the new value back.

- **The read waits for its create, and for nothing else.** A request whose
  `recall` asks for a value that an earlier request is about to make is held
  until that request is answered, for at most 25 seconds. Its pipeline then
  runs again from the start, so a step before the `recall` runs twice. A
  read that waits leaves late, and the run page counts it as late.
- **Copies stay together.** At Volume 10 the third copy of the read gets the
  number the third copy of the create remembered. A read with more copies
  than the create falls back on the create's first copy.
- **A failed create skips its reads.** When the create got no answer, when
  its After section failed, or when it remembered no value (`remember` with
  nil, as in the example for an answer without a number), the read is not
  sent. It is counted as **skipped**, not as failed, so one failure does not
  look like many.
- **A value nobody creates goes as recorded.** `recall` gives the recorded
  value back when no request of the window makes it, such as an order
  created before the window.

To know which request makes which value before any is answered, the run
first runs the After section of each recorded request once on its *recorded*
answer, as a dry run in which `remember` only notes the name and the
recorded value. So call `remember` wherever the recorded answer has the
value, whatever the new answer looks like.

An After section that fails shows among the row's notes on the run page,
with its error. The request itself is not counted as failed for it. An answer larger than 1 MB is not read: its After section
does not run, and the requests that recall its values are skipped. A
remembered value may be 64 KB at most, and a run's values 64 MB together.
A script that has read a store marked secret cannot remember anything,
because a recalled value is not kept secret; `store.put` has no such
check ([secret stores](caching-and-store.md#secret-stores)). The After
section is a run of its own: the variables the Before section set are not
there.

`res` in After has `headers`, `body`, `json` and `content_type`, but no
`status`; `recorded.res` has `status` as well.

Saved requests at a steady rate have no copies and no recorded answer:
`recorded` is nil, and they share one set of remembered values. Give a fixed
text where the recorded value stands, the same in both:

```lua
-- After, on the answer to the create
remember("order", "latest", res.json and res.json.id)

-- Before, on the read
return "/orders/" .. recall("order", "latest")
```

The read then gets the order that the latest create made. A `recall` there
never waits and its request is never skipped: before the first value is
remembered, or when a create fails, it gives the latest value there is, or else
the fixed text.

The pipeline under **Prepared by** is a private one. It runs as last saved and
needs no release. Its Implementation is a **Continue** step, `recall` goes in a
Script step under Before and `remember` in one under After:

```yaml
name: Read the latest order
private: true
host_pattern: '*'
before:
- id: order-path
  plugin: script
  settings:
    source: return "/orders/" .. recall("order", "latest")
    targets:
    - output: body
      to:
        in: url
        name: path
implementation:
- id: continue
  type: continue
```

Outside a simulation's run, in Replay and in a preview, `remember`
does nothing and `recall` gives the recorded value back.

### What answers

The rules under **What answers** decide what answers a call. That goes for the
requests you send and for every call they lead to, such as a pipeline's
Request step. The first rule that matches decides, so the order matters; move a
rule with its arrows. A rule matches a host, or any host, and may have
conditions on the request, but none on the body: the rule is chosen before the
body is read.

- **Mock** answers with the [mocks](mocks.md) you choose. A mock that is
  switched **off** can be chosen too, and then answers simulations alone. One
  that is **on** goes on answering ordinary traffic as well. A mock answers the
  calls its conditions match: one without conditions answers nothing, and
  **Start** refuses it.
- **Real system** lets the call through, if the host is one a tenant admin has
  [allowed](#allowed-hosts). **Prepared by** runs a private pipeline on each call
  just before it goes out. A request that may change something (any method but
  GET, HEAD, OPTIONS and TRACE) fails until you tick **Let requests that change
  something through**.

- **Recorded answers**, for a simulation with a recorded window, answers a
  call with the answer it got when it was recorded. The response time is the
  recorded one times the number you give: 1 answers as recorded, 2 twice as
  slowly and 0 at once.

**Everything else** says what happens to a call no rule matches: the recorded
answers, the mocks you choose there, or nothing. The first window copied into a
simulation that has no mocks there sets it to **Recorded answers**. A call
nothing answers fails and is counted. It is never passed on.

Recorded answers belong to the requests of the window. A simulation that
answers from the recording does not start unless a row of recorded requests,
or **Everything else**, has a Volume above 0, and removing the window sets
**Everything else** back from **Recorded answers** to its mocks.

A call finds its recorded answer within the request it belongs to. The request
a run sends gets the answer the client got. A call it leads to gets the answer
of the recorded call with the same number in the **sequence header**, when one
is set and the recording has that number. Otherwise it gets the answer of the
recorded call in the same place among the calls to the same method, host and
path, in the order they arrive. A call with no recorded answer fails and is
counted.

**Matching calls**, under **Recorded window**, has two settings for systems
that the trace alone does not follow. They take effect when the window is
copied again.

| Setting                 | What it does                                                      |
|-------------------------|-------------------------------------------------------------------|
| **Sequence header**     | The request header in which another system numbers its calls, such as 1, 2 and 2.1 |
| **Correlation headers** | Request headers whose value ties a request to the calls made for it, with commas between them |

When no rule covers a saved request, the page says so before you start:

- **Answer with the recorded answer…** makes a mock of the answer the request got
  when it was recorded, and adds a rule that uses it: for its path only, or for
  every path of the host. The mock is switched off, so it answers no ordinary
  traffic, only simulations that choose it. Without the button, the recorded
  answer is no longer stored, or **Tests** is turned off.
- **Add an empty rule** adds a rule for the host, for you to say what answers.

### What the rules mean for each call

For a simulation with a recorded window, this list shows every request the
window holds by method and host, the row that sends it, and under it the calls
it led to, each with the rule that matches it and what answers it. Each
request that is sent also shows what answers the request itself, with the rule
that says so. It follows
the rows and rules as you change them, before you save. A badge says how many
calls a rule would answer from the recording have no recorded answer.

The list holds the most frequent calls, and says so when there are more. It
knows the method, the address and the port of a call. A condition on anything
else, such as a header, is not applied in it, and the list says that too.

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
the requests that wait for an answer are cut off. **Run again** starts a new run
of the simulation as it is saved now, and **Setup** in the left menu opens the
simulation. The menu lists the latest runs too. Under a simulation's setup, a
line says how the latest run goes or went, with **Watch** or **Open**, and
**Stop** while it goes.

**Start** is refused, with every reason, when nothing would be sent, when a
chosen mock has no conditions, when a saved request cannot be sent from this
instance, when the rates are above what a run may send, and when the simulation
runs already.

A badge beside the run's status says how its requests went: **None failed**,
how many failed, or **All failed**. A run that is **Finished** ran to its end,
whatever the answers were.

- **Time**, **Sent** and **Rate** say how far it has come. **Pace** says whether
  the requests leave at their planned times. It is **Behind** when 5 of 100
  requests of a row left later than they may: 100 ms, or for a row that sends
  seldom a quarter of the time between its requests, one second at most.
- The chart shows what was sent over time, with the failures at the bottom of
  each bar. A failure stands at the second its request was sent.
- The box above the tables keeps the rows whose name or host has the text you
  write, and **Only with failures** those where something failed.
- **What was sent** has a row for each saved request, each row of recorded
  requests and **Everything else**. Open it for the calls its
  requests led to. **Requests** opens the monitor on the run's requests with the
  row's method and host, so those of another row can be among them, and **Failures** on those answered
  400 or higher. A request has failed when it got no answer or a status of 400
  or more. A pipeline that prepares the row is named under it.
- **Values passed between requests** is there when scripts remembered or
  recalled values. It has a row for each name: how many values were
  **Remembered**, how many requests **Recalled** one, how many found none and
  went out with the recorded value (**Not found**), and how many **Waited** or
  were **Skipped**. A name that is recalled and never remembered is often
  misspelled in one of the scripts.
- **What answered** has a row for each rule, and says when a host's highest rate
  held calls back.

A run that played a recorded window also says which pass it is in and the
playback speed. Its two time columns show the time the same requests took when
they were recorded, then the time in this run, and **Only slower than
recorded** keeps the rows that took longer. A row says how many of its requests
were left out because they cannot be sent as they are. A rule that answers from
the recording says how many calls had no recorded answer, and how many were
answered by their place among calls that may have arrived in another order.
**Pace** says how many requests the run got from its copy of the window after
they were due.

The slowest 5% is the time that 95 of 100 requests were faster than. The times
are rounded up, by a fifth at most.

A run ends by itself when its time is out, when too many requests fail, when
the simulator is turned off, when it prepares requests with a pipeline and
Pipelines are turned off, or when the one who started it may no longer run
simulations in the tenant. A tenant can have three runs going at once, and a
proxy ten. The page then says why. Its setup and
result are kept with the simulation, under **Runs**, until the simulation is
deleted.

The requests are recorded like any others and marked **Simulated**.
**Show in the monitor** lists the run's, and there the run's name opens its page
again; the **Simulation** filter
([Recording](recording.md)) finds what simulations sent. They are left out of alerts, clients'
usage and usage plans. A call that a system makes back into the proxy during a
run is answered by the run's rules too, but it signs in with its own
credential, checked as in ordinary traffic, and counts against its client's
usage plan.

When the recorder cannot keep up, it holds connections back, and the page says
for how long. Response times from then are longer than the systems' own.

### Where a run is sent from

The setup page says under **Sent from** where a run would be sent from now.
With no load nodes, the instance that runs the simulation sends the requests
itself. It then shares its processor with the traffic it is testing, so such a
run shows how the systems behave rather than the most the proxy can take.

Whoever runs the installation can start
[load nodes](installing.md#load-nodes-for-simulations): more copies of the
program that only send. A run started while there are load nodes is split
evenly between them, and the instance sends nothing itself. A load node that
is started later joins the next run.

- Each load node sends through up to 500 connections of its own.
- A load node reaches the instance over the network, unencrypted, and signs
  in with a login made for the run that is valid until the run ends. Anyone
  who can read that traffic can use the login for as long. Keep load nodes
  and the instance on a private network you trust.
- The run's page lists the load nodes under **Sent from**, with what each
  has sent.
- A load node that is lost during a run is marked **Lost at second** with
  the second. The run goes on with the others, and what the lost one had
  left of the saved requests is counted as not sent. What it had left of a
  recorded window is not counted. With the last load node lost, the run
  ends.
- A pipeline that prepares the requests runs on the load node. A counter it
  keeps in a store that is local to each instance counts on each load node
  apart, so two load nodes hand out the same numbers. Use a synchronized or
  persistent store for a number that must not repeat.

## With the assistant

The [assistant](assistant.md) can list the simulations and their runs, say how
a run went and why its requests failed, and set one up from requests you have
saved. It asks you before each start, on a card that says how much is sent, for
how long and which real systems answer. It can stop a run that you started. It
cannot copy a recorded window or allow a host.

## Allowed hosts

No simulation can reach a real system until a tenant admin allows it on the
tenant's [**Simulator**](app:/tenants/{tenant}?tenants_tab=simulator) section. A
host is an exact one (`orders.example.com`) or every host below a domain
(`*.example.com`). When several cover a host, the narrowest decides.

**Highest rate** is optional: the most calls a second that all of the tenant's
runs together may send to it. A call over it is held back until there is room,
for 30 seconds at most, and then fails. A change takes effect at once, also for
a run that is going.
