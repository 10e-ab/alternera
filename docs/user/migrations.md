---
title: Migrations
section: Testing
order: 24
summary: Follow an integration on its way here from another platform, compare the new pipeline with the old platform, and switch to it one environment at a time.
verified: "0.9.0"
---

A migration follows one integration that you move here from another
platform. The old platform goes on answering while the new pipeline is
compared with it on the recorded requests. When you trust the pipeline you
switch to it, one environment at a time. The
[**Migrations**](app:/migrations) page lists them. It is there when both
**Migrations** and **Pipelines** are on under the tenant's
[Features](tenant-settings.md#features)
([open them](app:/tenants/{tenant}?tenants_tab=features)).

## The list

Each row says, for every environment, who answers and how the last comparison
came out there. **What's next** names the next step: **Needs a pipeline**, a
comparison to make, differences to review, **Ready to switch**, a site to mark
as done, or **Done**. When the comparison is good and the pipeline still cannot be
switched to, it says why instead: **Pipeline is turned off** or **Not released
in** the environment. The page of a migration says the same in a sentence, after
**Next:**.

## Starting one

Choose **New migration** and give it a name, the
[reverse sites](reverse-proxy.md) its requests come in through, one for each
environment. A site's environment is the one set on the
[site](app:/tenants/{tenant}?tenants_tab=reverse_sites). One with no environment
set is listed as **Live (default)**.
Which requests belong to the migration you say with the same
[conditions](pipelines.md#conditions) as a pipeline's, such as a method and a
path. Without any, every request of the sites does. Conditions on the client, its
address and the key exchange are not offered, because a recorded request cannot
be matched on them here. The new pipeline and
more sites can be added later with **Edit** under **Actions**. A pipeline can be
in one migration only. A tenant admin
or a developer does this; every member can read.

A migration can belong to a [request](requests.md) or a [spec](specs.md).
**Start a migration** in the **Migrations** part of either fills that in, and
both list their migrations there.

## An environment at a time

The page of a migration has a card for each environment. The line in it says
how far you have come there: **Record**, **Compare**, **New pipeline
answers**, **Keep checking**, **Done**. **Keep checking** is there only for
requests that [can be checked after the switch](#keep-checking). Under the line
stands who answers now, and the button that changes it:

- **Switch to the new pipeline** makes the pipeline answer from the next
  request on. The [pipeline](app:/pipelines) has to be enabled, and in an
  environment that takes releases a [release](pipelines.md#releases) with it has to
  be [live there](app:/pipelines?pipelines_tab=releases). Until then the button is
  off, and the card says which of the two is missing. The dialog names the pipeline
  and the host, and says what the comparison leaves open.
- **Switch back to the old platform** undoes that, also from the next request
  on.

Where the pipeline answers, **Mark as done** says that you no longer need the
old platform there. It turns **Compare** off and changes nothing for clients.
**Not done yet** takes it back, and so does switching back. Turn **Compare** on
again to go on comparing.

Until you switch, no client reaches the pipeline in that environment, even when
it is enabled or released. The list of pipelines still shows it as enabled. An enabled pipeline that already answers clients
stops when you put it in a migration. A call with a
[draft token](work.md#calling-a-draft-from-outside) for what is saved still runs it, so you can try it.

If the pipeline is turned off or deleted after the switch, or a release without it
is made live, the card says **The new pipeline does not run**, and requests go on
without it.

A migration that gets another pipeline starts over: the old platform answers in
every environment, and what was compared and decided is gone.

While a migration has a site, the site keeps its environment and cannot be
deleted. Turn the pipeline off before you delete a migration whose old platform
still answers somewhere, or take its pipeline away. Deleting a migration removes
what was compared and decided; the recorded requests and the pipeline stay.

## Comparing

Turn on **Compare** in the environments whose requests you want to compare. The
comparison runs the pipeline on up to 100 of the newest recorded requests of each
with the recorded backend answers, as in
[comparing many requests](flow-comparison.md#comparing-many-requests), so
nothing is sent to the backends. **Compare again** runs it once more. Requests that the old platform did not answer, such as
one refused at the site's sign-in, are left out, and so are those of the last short
while. A comparison runs while the page is open; leaving the page ends it.

The old platform's own backend calls have to be
[recorded](flow-comparison.md#what-has-to-be-recorded) too, because they answer the
calls the pipeline makes. A request without any recorded backend call is **not
compared** when the pipeline makes one, and the list says **The recording has no
backend calls**. It is so when only the clients' requests pass through here and the
old platform calls its backends directly. It says nothing about whether the
pipeline is right, and while no request can be compared the migration is not shown
as ready to switch.

Each difference is listed once. It names the environments it comes from, each
with how many of the requests compared there have it, as in **Test: 3 of 9
requests**. Choose one under **Show**, or select **Show** in the card of an
environment, to see only its differences. A difference is decided once, for all
environments:

- **Accept the new way** when the pipeline is right.
- **Ignore from now on** when the difference does not matter.
- A difference that a later comparison no longer finds moves to **Fixed**.

The last decision has **Undo**, and what is under **Accepted** and **Ignored** can
be opened again. **Open the newest request** shows a difference in its whole
request, [call by call](flow-comparison.md).

Failures are listed first: a step that failed, and an answer whose status became an
error, such as **Status 200 → 502**. **Accept the failure** and **Ignore the
failure** ask once more, because clients would get it. Each pair of statuses is a
difference of its own, so an accepted 200 → 502 does not cover a 200 → 400.

The card of an environment says how its last comparison came out:

- **3 of 9 differ** while one of the differences of those requests is open.
- **3 of 9 differ, all reviewed** when all of them are accepted or ignored.
- **3 of 9 fail, all reviewed** when the new pipeline fails on them. The list of
  migrations and the dialog that switches say so too.
- **3 of 9 not compared** when those could not be compared.
- **All 9 the same** only when no difference was found.

## Keep checking

When the pipeline answers, **Compare** stays on, if it was on, for requests that
only read (`GET` and `HEAD`). The dialog that switches says so. Each comparison then sends copies of up to 50 of the newest of
them to the old platform behind the site, and compares the pipeline with what it
answers now. The copies carry the client's own headers, go to nobody but the old
platform, and are recorded. A request is copied once.

**Compare** is not possible after the switch when:

- the migration is only about requests that change something. The old platform
  would do each of them twice, such as creating an order again;
- the site has no upstream, so there is no old platform behind it;
- the site requires clients to sign in, because what they sign in with is not
  recorded.

A request that could not be checked is listed with the reason, for example that
the recording masks its credentials or that the client's sign-in has run out.

## Clients keep their client ID and secret

When the old platform checks a client ID and secret, the clients can go on
sending them after the switch:

1. Add each client's pair under
   [Existing client IDs and secrets](members-and-clients.md#existing-client-ids-and-secrets),
   and put the clients in a group.
2. In the site's form, set **Sign-in** to Optional, tick **Existing client
   ID and secret**, and turn on
   [The upstream still checks them too](reverse-proxy.md#asking-clients-to-sign-in).
   The old platform goes on receiving and checking the same headers.
3. Before you switch, enable a pipeline on the migrated path that refuses
   requests outside the group, with the answer the old platform gave.

## Telling the spec

When the migration belongs to a request that changes a spec, or to a spec, an
accepted difference has **Propose for the spec**. Write in a sentence what the
spec should say. It becomes a scenario that the request adds, gets the request's
usual approval, and reaches the spec when the request is built. A migration that
belongs to a spec gets a new request for it. **Undo** or **Open again** takes the
sentence off the request, unless it was built.

## With the assistant or a script

The [assistant](assistant.md) and [MCP clients](mcp.md) can do what these screens
do: list the migrations, read one with its differences, start and change one,
compare, decide differences and switch. The assistant asks you before it changes
a migration, compares one or decides a difference, and it asks **each time** before it switches,
and before it accepts or ignores a failure, whatever you allowed before. The card names the pipeline, the host and what is
still open. It sees the values that differ only where the tenant lets it
[read traffic](assistant.md#what-the-agent-may-read).
