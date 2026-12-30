---
title: Alerts
section: Tenant administration
order: 42
summary: What has gone wrong or is about to, what it is about, who has it and how it ended; Alternera's own watching, a pipeline's Raise an alert step, and who is told.
verified: "0.9.0"
---

An alert says that something has gone wrong, or is about to: calls fail,
answers are slow, a system has gone quiet, a client is refused, or a
pipeline knows that orders are not getting through. An alert is about one
or more things: [systems](systems.md), a pipeline, an API you publish, a
client, or a host nobody has named as a system yet. There are no severity
levels to set. Who hears about an alert follows from the parts people
have in the systems it is about ([People](people.md)), and most alerts
end by themselves when what raised them ends.

Alternera watches all traffic, whether or not a host has been named as a
system. An alert about a host nobody has named says so, with **Name it**,
which opens [Systems](app:/systems) to add the system the host belongs
to.

## The list

[**Alerts**](app:/alerts) in the sidebar (**G E**) lists the
alerts raised in the time range, newest first. The number beside its name
is the open alerts nobody has.

Three tabs in the sidebar switch between [**Alerts**](app:/alerts),
[**Rules**](app:/alerts/rules) (see [below](#rules))
and [**Solved before**](app:/alerts/kb); each tab shows how many there are:
the open alerts, the rules, and the entries.

**Alerts in the selected time range** is a card with the figures (open
now, that nobody has, raised, how many ended by themselves, the typical
time until over) and three graphs. Its chevron folds the graphs away and
leaves the figures on one line; the address keeps it folded.

The filter below it narrows the list:

- **Search**: a word, any thing an alert is about, a person or a
  pipeline.
- **State**: **All**, **Open** or **Over**.
- **Time range**: the alerts raised in the last 30 days unless you pick
  another range, the same choice the monitor's time range offers. The ‹
  and › beside it step to the window before or after (the week before,
  the 7 days before), and **Custom** asks for a From and a To.
- **About**: one thing the alerts are about.
- **Who has it**: **Anyone**, **Me**, **Nobody**, or a person who has
  one.

The sidebar has quick filters for the same list: **All alerts**, **Open**,
**Nobody has it** and **Mine**, the last two of the open ones. They set
**State** and **Who has it**, and each says how many alerts it leaves
within the time range and the other filters.

It says how many alerts it shows of those in the time range; **Clear**
puts every field back and **Refresh** reads the alerts again. Everything
on the page follows the list: the figures, the graphs and the table.

The graphs are filters too. A day's bar in **Raised per day** (one bar
for each day of the time range) narrows the list to that day; a thing in
**What they are about** sets **About** to it; a line in **What raises
them** narrows it to what raised them. Click it again to let go, or use
the × on the chip above the table (**Day:**, **Raised by:**). An alert
about three things counts once under each of them. **Everything**,
**Systems**, **Pipelines**, **APIs and clients** and **Hosts, not named**
above the bars pick which kind of thing the bars show; the list stays as
it is. The filter, the time range and the graphs' picks are in the
page's address, so a narrowed list can be kept as a bookmark or sent as a
link.

Each row says what is happening, what it is about (a chip for each thing,
which narrows the list to it), what raised it, when, how long it lasted,
its state (**Open**, **Quiet**, **Over**) and who has it. **I have it**
opens the alert to take it.

## One alert

An alert's page has its sentence as the title and the detail under it.
The line under that says its state and how long it has lasted, what it
is about, what raised it, who has it, and when it closes by itself. A
system's chip opens the system, a pipeline's the pipeline, an API's the
API and a client's the tenant's clients; a host nobody has named has
**Name it**.
**I have it** takes it; **Give it back** leaves it to nobody.

- **What is happening**: the first system's recorded calls per minute
  over the last hour (or the hour before it ended), refused ones apart:
  a call is refused when it got no answer or a status of 500 or more (an
  alert about no system shows none); **What it touches**, the pipelines
  those calls went through and how many of their calls were refused;
  **As it happened**, the alert's timeline: raised, raised again, who
  was told, who took it, quiet, tasks made, and how it ended; and **The
  last refused call** since the alert opened: its method and address,
  its status and how long it took, and the start of the answer, with
  links that open it, or all the refused calls, in
  [**HTTP**](app:/monitor?monitor_tab=http). In the rail, **In short**
  says how many calls were refused since the alert opened, what its
  pipeline keeps and lost when its [Raise an alert](plugin-raise_alert.md)
  step says so, and how often the same alert happened before.
- **What to do**: first the [Solved before](#solved-before) entry for
  this alert, if there is one: its steps to tick off as you go, and
  **Was this the right entry?** with **It helped** and **Not this**. Under
  it, **Also close**: other entries whose words are like the alert's.
  Then what each system's page says under **Good to know**, what ended
  the same alert before, and **Draft it with the assistant**, which
  drafts a message to the people who run the systems for you to send. When the
  alert is over, **Draft what was learned** asks the assistant to write
  an entry, or additions to the one that was shown, for you to check.
- **Who was told**: who, why (their part in a system it is about, or
  looking after its pipeline or API), how, and when. An alert about a
  host nobody has named tells the tenant's admins, since nobody has a
  part in it. Outside contacts are listed as not told. Nobody is told
  twice about the same alert while it is open. People
  without a login are listed with **Mail** and are sent a mail with what
  happened, which answers to the first system's
  [mail address](conversation.md#mail-forwarded-to-alternera), so a reply
  lands in that system's conversation. Each mail sent, or not sent, is a
  line in the timeline. Mail to people other than the administrator is
  under licensing; without it they are listed, and the timeline says they
  were not mailed.
- **Before**: the same alert about the same thing, earlier: when, how long
  it lasted, how it ended and who had it. What ended it then is the first
  thing to try now.

The right-hand column holds what to do with it:

- **Make it a task** adds a task given to you, which comes from the
  alert ([Building a request and tasks](work.md)).
- **Ask the assistant to look into it** opens the assistant with the
  alert: it reads the alert, the system and its calls, and says what it
  makes of it. It does not close the alert.
- **Quiet for an hour** marks it quiet until then.
- **Close it by hand** asks how it ended and closes it; **Open it again**
  reopens one that is over.

## Rules

[**Rules**](app:/alerts/rules) lists the
rules Alternera watches all traffic with, your own rules, and the
pipelines that raise their own alerts. Every member reads it; a tenant
admin changes it, and adds a rule with **New rule** beside **Your own
rules**.

### Watched by Alternera

The fixed rules, on from the start with nothing to set up.

| Rule | When it is raised, as Alternera sets it | When it ends |
|---|---|---|
| Calls are refused or fail | More than 20% of at least 10 calls to a system or host in the last 5 minutes fail (refused, or answered 500 and above) | After 10 minutes under the share |
| Answers are slow | The typical answer of at least 5 calls in the last 10 minutes takes more than 3 times the usual for that hour of the day | After 10 minutes back to usual |
| A system goes quiet | No calls for 24 hours to a system that had calls on at least 5 of the last 7 days | The next call |
| A host cannot be reached | Calls in the last 3 minutes and none of them answered | The next answer |
| A client is refused | A client gets more than 100 answers of 401, 403 and 429 from an API you publish in 60 minutes; about the API and the client | After 30 minutes without it |
| A schedule did not run | A pipeline's schedule has not started 10 minutes after its time; about the pipeline | When it starts |
| HTTPS could not be inspected | At least 1 HTTPS connection in 10 minutes went through unread because the proxy could not make a certificate for the host; one alert, about up to 5 of the hosts. Low urgency: it mails nobody | After 30 minutes without it |

The last rule does not count hosts you chose to pass through, or a tenant
without an active [tenant CA](certificates.md#tenant-ca): that traffic is
not meant to be inspected.
[Troubleshooting HTTPS](troubleshooting-https.md) says what to look at
when it is raised.

Two more rules are listed as not watched yet: a certificate about to run
out, and messages piling up on a queue. Alternera does not record what
they need yet; their numbers are kept for when it does.

Open a rule to change it. Its sentence holds every number and choice in
it: for a failing rule the share, what counts as failing (refused and 5xx
answers; refused, 4xx and 5xx answers; or refused calls only), the minutes counted, the fewest
calls, and the quiet minutes before it is over; for a slow rule the
typical answer or the slowest 5% or 1%, how many times slower, and
whether against the usual for the hour or a fixed time; for a refused
client which answers count (401, 403 and 429; 429 only; or any 4xx).
Below the sentence, a strip of 30 days shows how often the rule would
have raised with the numbers as you type them, from the counted calls of
those days. Save keeps the numbers that differ from Alternera's; **Back
to Alternera's numbers** drops them. The switch on each row turns a rule
off: it raises nothing, and its open alerts end.

**Different limits for a system or host.** A system, or a host nobody
has named, can have its own limits for a rule, or not be watched by it
at all, with a note saying why. The hosts offered are those with calls
in the last 7 days. **Use the usual limits** puts it back.

**Who is told.** Each rule says which people are told: who decides about
what it is about, who looks after it, who is told about it, and whether
those without a login are mailed. **Also** adds people by name. **How
urgent** is low, normal or high: shown on the alert and in the list; a
low alert is shown only in Alternera and mails nobody. **Quiet hours**
(UTC) keep a rule from mailing at night; its alerts are still raised.

### Your own rules

**New rule** writes a rule on some calls. **Watches traffic in** picks
the [environment](variables-and-auth-profiles.md#environments) whose
requests it counts: **Live** (the requests that run in no environment)
unless you pick another. A rule works there as soon as you save it; it
is not part of a [release](pipelines.md#releases) and needs none. The
list shows it in the **Watches** column, and **Copy to…** makes a copy in
another environment as a rule of its own, with its own limits and its
own switch, watching at once or turned off. To another tenant or
installation rules go by [export and import](import-export.md).
**Calls to or from** picks
them: a system, a host nobody has named, an API you publish, a client, a
pipeline, or all traffic. The line under it says what the alert will be
about: the system or host and each pipeline that made the calls; an API
or a client and each pipeline that made the calls; or the pipeline. On
all traffic, each system or host is judged apart. **Calls where** narrows
them with the same conditions a pipeline's
match uses: a path or URL (equal, starting with, containing, a wildcard,
a template such as `/orders/{id}` or a regular expression), the method,
a header, a query parameter, the protocol, the port, the client's address
or the client; every condition must hold, and none counts every call. A
rule on a system or a host can also count only the calls one pipeline
made: the calls it forwards, and the calls its Request steps make. A
rule cannot look at the body. It raises on
more or fewer than a number of calls or a share of them answered
with a status, 4xx, 5xx, refused, slower than a time, or made at all,
over 1 to 60 minutes. The alert says what you write, with `{count}`,
`{calls}`, `{minutes}` and `{system}` filled in. While you write it, the
strip shows how often it would have raised against the recorded calls of
the last 30 days, reading at most the newest 100,000 of them; a value the
recording masks is masked there, so a condition on it finds fewer. The
rule counts from the next call on, on every node.

A rule in Live on the calls one pipeline made says **Matches no call**
when no step of that pipeline, as Live runs it now, makes such a call:
after a release moved a step to another path, say, or when it never did. Activating
a release warns about that beforehand
([Releases](pipelines.md#releases)).

### How it counts

The proxy counts every call as it ends, recorded or not, with its answer
and how long it took: on the system its host belongs to, or on the host
itself when no system has it (up to 1,000 such hosts per tenant an hour).
A call that runs a [request's draft](work.md) or unsaved changes, and the
calls its steps make, are not counted, so trying a draft raises no alert
and ends none.

Alternera checks the rules every 15 seconds against those counts. One
alert per rule and thing is open at a time; while the condition lasts it
stays open and is raised again at most every 15 minutes. The counts are
kept for 31 days.

### Raised by pipelines

A pipeline raises its own alert with the step
[Raise an alert](plugin-raise_alert.md): a sentence and when it is over.
The alert is about the pipeline and the system it calls, with nothing to
fill in; the step can add systems or leave things out. The table lists
each pipeline with such a step, what it raises, what its alerts are
about, and how many it raised in 30 days.

## Solved before

**Solved before** ([**open it**](app:/alerts/kb)) is what went wrong
before, why, and what ended it, so that the next person finds it fast.
It is the third tab beside **Alerts** and **Rules**.

The assistant writes most entries: when an alert is over, ask it to
draft what was learned, and it writes a new entry or proposes additions
to the entry that was shown. A person checks every draft before it shows
on an alert. **Write an entry** writes one by hand.

The page has four figures (entries,
drafts waiting for a check, and the typical time until an alert was over
with an entry shown and without), a filter with a search over the entries' words, the
drafts waiting for a check with
**Check it**, and the entries: the problem, its system, which alerts it
shows on, how often it was used, how often it helped, and who checked it.

### An entry

An entry has a title, a sentence, a system, and five sections: **How to
recognise it**, **Why it happens**, **What to do** (one step a line),
**What not to do** and **How you know it is over**. Everything is edited
in place, the sections in Markdown (see [Writing in
Markdown](requests.md#writing-in-markdown)); a new entry is saved by the first thing written into it, as a
draft.

A draft says so above it, with **Publish** and **Discard the draft**.
Discarding a new entry deletes it; discarding the additions to an
entry leaves it as it was. An addition the assistant proposed shows under
its section, with where it came from, **Take it** and **Leave it out**.

- **The entry**: the five sections.
- **Used on**: each alert it was shown on, how long the alert lasted and
  whether it helped.
- **How it changed**: who wrote, drafted, edited, checked and published
  it, and when.

The right-hand column says where it shows: an entry shows on the alerts
about its system with the sentences listed under **Shows on**, which you
can add to and remove. An entry that helped on an alert starts showing on
that alert's sentence. It is also found by its words, so it can show on
an alert nobody linked it to. **How it has done** counts how often it was
shown and helped.

## Alerts on a pipeline

A pipeline's flow has an **Alerts** view beside Configuration and Tests,
with the number of alerts open about the pipeline on its button. It is
not offered for a new pipeline, nor for an earlier revision. On the left
is everything about the pipeline; on the right its flow:

- **Open now**: the alerts open about it, with **I have it** and a link
  to each.
- **What raises alerts here**: your rules on the calls the pipeline
  makes, with their conditions, a switch and how often each raised in 30
  days; each **Raise an alert** step in the flow; and the rules Alternera
  watches, whose usual limits apply here as everywhere else.
- **Before**: its alerts of the last 30 days that are over, and a link to
  all alerts about it.

A step something watches carries a mark: **Open** for a Raise an alert
step whose alert is open, **1 rule** for a Request step a rule of yours
watches. Click a rule on the left to light the steps it watches; click a
step to light it.

**New rule** writes a rule with the pipeline given: on anything it
calls, or on the calls to one system its steps call. Click a Request step
in the flow to fill in that call: its system, path and method. Say what
counts as wrong, and **Add the rule**. The line under the form says what
the alert will be about and who would be told. **Ask the assistant for a
rule** asks the assistant to write one from a sentence.

A rule made here is the same rule **Rules** lists, not a
copy. Rules are not part of a pipeline's revision: they count from the
moment they are saved.

### Rules in a request's draft

A [request's draft](work.md#pipeline-drafts) of a pipeline has an **Alerts**
view too. There you change, add and remove the rules as they should be once
the draft is live. The live rules stay as they are and go on counting, and
the draft itself never raises an alert.

- Only the rules about this pipeline can be changed there: on all of its
  calls, or on calls it makes. A rule about a system, a host or all traffic
  watches other pipelines too, and is changed under **Rules**.
- A rule the draft changes is marked **new**, **changed** or **removed**,
  with what changed and **Undo**. The draft's **History** lists the same
  changes beside the changed steps.
- When somebody changes the live rule meanwhile, both changes are kept if
  they are about different things. If they are about the same thing, the rule
  says **Changed in both places**, and you choose which one holds before the
  draft can go live.
- A developer or a tenant admin prepares the changes. **Only a tenant admin
  makes them live**: a developer who tries is told why it stops, and nothing
  is saved. The assistant can prepare them, never make them live.

The changes go live with the pipeline, in the environment each rule watches:
when the draft is made live or, with [release
control](pipelines.md#releases) on, when a release that holds the
pipeline's new version is activated. Until then they are listed on the pipeline's
own **Alerts** view under **Waits to go live**, where a tenant admin can also
drop one. Discarding the draft discards its changes. A rollback of the pipeline does not take the
rules back.

## Alerts on a system

A [system's page](systems.md) has an **Alerts** tab: one card with three
tabs of its own, each a list.

- **Open**: the alerts open now about the system, with what else each
  one is about, since when, and who has it. **I have it** takes one.
- **Before**: its alerts of the last 30 days that are over, newest
  first, with what raised each one, how long it lasted and how it ended;
  links to all alerts about the system and to its entries in Solved
  before.
- **What raises them**: everything that can raise an alert about the
  system. Your rules on the calls to it, each with a switch; each Raise
  an alert step of a pipeline that raises alerts about it, with a link
  to the pipeline; and each rule Alternera watches by itself, with the
  limits that apply here. A rule with its own limits for the system is
  marked **Own limits here** and shows the usual limits beside its own;
  **Use the usual limits** drops them. **Set different limits for** the
  system opens **Rules**. The switch turns a watched rule off for
  this system alone.

**New rule** writes a rule on the calls to the system, made by any
pipeline or one of those that call it, and shows under the list how
often it would have raised an alert in the last 30 days and who would
be told.

## The assistant and the API

The MCP tools `list_alerts`, `get_alert`, `raise_alert`, `update_alert`,
`alert_rules`, `own_alert_rules` and `save_own_alert_rule` (with
`made_by` for the calls one pipeline made) do the same
from the assistant or a client, and
`search_solved_before`, `get_solved_before` and `draft_solved_before`
read and draft entries: see [MCP](mcp.md). A draft from the API waits for
a person's check like the assistant's.

With `request` and `pipeline_id`, `own_alert_rules` and
`save_own_alert_rule` read and change the rules in that [request's
draft](#rules-in-a-requests-draft), and nothing is live. When the assistant works on a request,
a rule about a pipeline the request changes can only be changed there.
