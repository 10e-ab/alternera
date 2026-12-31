---
title: Test staleness
section: Testing
order: 22
summary: How the proxy notices that a mock no longer matches what the upstream returns, and what to do about it.
verified: "0.9.0"
---

A mock freezes an upstream response. The upstream moves on. Staleness
detection compares each enabled mock with the recorded traffic that has
gone through the proxy since, and puts what it finds in the mock's
**Updates Available** list on the [tests list](tests.md#the-tests-list),
where the **Update** badge and **Review N updates** point at it. This
page explains when a check runs, what it reports, and how to take a
change into the mock or silence it for good.

Pipeline tests' recorded answers are checked the same way, from the
flow's **Tests** tab, but on their structure by default:
a status class, a content type family, the JSON key paths and the
presence of the headers the pipelines read, not the values. A test can
be set to compare in full, as a mock is; see
[Stale answers](pipeline-tests.md#stale-answers).

## In practice

1. On the [**Mocks & Spies**](app:/tests?tests_tab=mocks_spies) tab
   press **Check staleness** on a mock, or on a group to check every
   mock under it. With the gated [automatic scan](#automatic-scanning)
   this happens on its own, every four hours per mock by default.
2. A mock whose recorded response no longer matches live traffic gets an
   **Update** badge, and its group an amber count.
3. Press **Review N updates** to step through the findings.
4. For each one, either take the new value into the mock (**Change this
   mock to …**, **Update mock headers**, **Update mock body**) or tell the
   checker the difference does not matter with an ignore rule
   ([accepting and ignoring](#accepting-and-ignoring)).
5. A field that changes on every response — a timestamp, a request id —
   belongs in an ignore rule, per mock or tenant-wide, so it stops
   raising findings.

### Switching checks off

The **Staleness checks** card on the tenant's
[**Auto-mock and staleness**](app:/tenants/{tenant}?tenants_tab=automock)
section has two checkboxes, both on by default: **Check mocks** and **Check
pipeline tests**. With one off, that kind of test is not checked at all:
the scheduled scan passes it over, its **Check staleness** buttons are
hidden, and asking anyway (an open page, the API or an assistant tool)
is refused with a note that the checks are off. Updates already found
stay in the list to review, apply or dismiss. Switching a kind off needs
no licence.

### Checking a mock now

**Check staleness** on a mock's row (the **Actions** menu, or the ⋮ menu
in the tree) runs the check at once in the page's own process —
nothing is queued. The toast says **Checking for updates...**, then
**Found N update(s) for this test** or **No updates found**; when
something was found the row expands to show it. The group action checks
every mock under a group, three at a time, and ends with **Checked N
tests, found M update(s)** or **Checked N tests - no updates found**.
This works on every installation: `test_staleness` is a free feature.

### Automatic scanning [pro]

An hourly cron tick (`TEST_STALENESS_CRON` overrides `0 * * * *`) fans
out one job per tenant, and each job re-checks every enabled mock that
has not been checked within `staleness_check_interval_hours` (default
4), so staleness surfaces without anyone pressing a button. Every check,
manual or scheduled, stamps the mock's last-checked time even when it
finds nothing.

The scan and the tuning of the five `staleness_*` settings are both
gated by `advanced_staleness`. Without it the tick logs that scanning is
not licensed and does nothing; checks still run whenever you press
**Check staleness**, with the default tuning — values stored while the
tenant was licensed are not read.

The five settings are on the **Staleness detection** card of the
tenant's
[**Auto-mock and staleness**](app:/tenants/{tenant}?tenants_tab=automock)
section (tenant admins; see [Testing](tenant-settings.md#testing)) and are
hidden without the gate: **Sample size** (1–100), **Similarity
threshold** (0–1, in steps of 0.05), **Lookback window (hours)**
(1–720), **Check interval (hours)** (1–168) and **Most pending
candidates** (1–100). Setting one back to its default is allowed
without the gate.

## Findings

A check reads the tenant's HTTP exchanges from the last
`staleness_window_hours` (default 24), and none recorded before the
exchange the saved answer came from (the one an update took, or the one
the mock or test was made from): older traffic is not a newer version,
and would offer a change you just took back in reverse. It reads those
that were *not* answered by a mock
and that completed — an exchange the client or upstream aborted, or that
the proxy refused, is never a source. When the mock has a method
condition only that method is read; a mock without one sees every
method. Where the URL condition allows it the read is narrowed to that
URL prefix, and the exchanges are then scored for similarity (method,
path, query keys, header names and status family) against the mock; only
those at or above `staleness_similarity_threshold` (default 0.7) go
further, and a run looks at no more than 1,000 of them.

Before an exchange may be offered as an update it has to pass the
**relevance gate**: the mock's own enabled conditions are replayed
against the recorded request (with `{{VARIABLE}}` references resolved),
the URL and method must agree, the two requests' query parameters must
be the same keys with the same values, and for `POST`, `PUT` and `PATCH`
the request body must be the same request — byte-equal, JSON-equal or at
least the same JSON key structure. A body-carrying request whose body
was not stored can never become an update; for other methods the body is
not looked at. The `ALTERNERA-TEST-ID` condition has one nuance:
traffic that carries no test id at all satisfies it. A request that
sends the id is answered by the mock, so the traffic that shows what the
upstream returns today is the traffic without one. A request that sends
a *different* test id is addressed to another mock and fails the gate.

One check can leave four kinds of entry in the list:

| Entry                     | Meaning                                                                                              | Can update the mock |
|---------------------------|------------------------------------------------------------------------------------------------------|---------------------|
| Update candidate          | The same request now gets a different response; the diff is shown                                    | Yes                 |
| Status finding            | Traffic in the same status class keeps returning another status (`200` recorded, `201` seen 14 of 60) | Only the status — it asks a question |
| Content-type finding      | The endpoint answers with a different content-type family; bodies are not compared across families   | Headers only        |
| Body drift finding        | Same-endpoint traffic that is *not* this request carries a different JSON shape                      | Only by override    |

Candidates are ordered by similarity score. A check creates at most
`staleness_sample_size` (default 10) of them, and never more than would
bring the mock to `staleness_max_pending_candidates` (default 10)
pending entries; a mock already at that cap is skipped until you clear
some. The status and drift findings sit outside that budget, one of each
per mock, refreshed in place on every check. An exchange that was
offered once — applied, dismissed or still pending — is never offered
again, and a diff identical to one already pending is not created a
second time.

Fields whose values differ *between the live responses themselves* —
request ids, timestamps, counters — are volatile, not stale: a candidate
made only of volatile value differences is not created, and a mixed one
flags those paths as **likely volatile** in the review. It takes at
least two live responses to the same request to call a field volatile;
with one, nothing is flagged.

The status finding's "14 of 60" counts every similar exchange in the
window, whichever status class it carried; only the ones in the mock's
own class can ever become sources. Until the finding is answered,
traffic with the other status contributes no body or header candidates.

A dismissal also covers later exchanges, for as long as the mock's
response stays as it was:

- A change is not offered again when every field and header it touches
  was part of a change you dismissed and arrives at the same value; a
  volatile field only has to match by name. So a dismissed `version: 2`
  stays dismissed, `version: 3` comes back, and a timestamp that differs
  every time does not.
- A status or drift finding stays dismissed until a new status or path
  shows up, or until its share of the traffic grows by 25 percentage
  points or becomes the majority: "201 seen 1 of 60" and "201 seen 55 of
  60" are different questions.
- Editing the mock's status, headers or body ends every dismissal.
- A check consults the 200 newest dismissals of the mock as it is now,
  so a very old one can come back once more than 200 newer ones exist.
- A check that hid something says so: **No updates found (2 already
  dismissed, not shown again)**.
- Candidates the sweeper dismissed because ignore rules cover them do
  not count; remove the rule and the change comes back.

To see what a mock's dismissals are hiding, expand its row on the
[tests list](tests.md#the-tests-list) and open **Dismissed changes**. It
lists every dismissal that still hides a change, newest first, with when
and why it was dismissed, plus older dismissals made before changes
could be compared, which hide nothing. **Restore** takes one back: the
candidate is pending again, the mock shows **Updates Available**, and
later checks offer that change again. A restore does not count against
`staleness_max_pending_candidates`, so it can take a mock past the cap;
checks then skip that mock until enough of its candidates are settled.

An agent does the same with the [MCP tools](mcp.md)
`list_dismissed_changes` and `restore_dismissed_change`, and a script
with the JSON:API:

- `GET /api/json/tenants/:tenant_id/test-update-candidates/dismissed/:test_id`
  lists the dismissals that hide a change.
- `POST /api/json/tenants/:tenant_id/test-update-candidates/:id/restore`
  takes one back. It needs `developer` or `tenant_admin`, and answers
  409 `not_dismissed` for a candidate that is not dismissed, and 409
  `covered_by_rules` for one that ignore rules, or a pipeline test's
  structure-only comparison, dismissed: those come back only when the rule
  or the comparison changes.

Both answer with the kind of change, the parts it touches (`body`,
`headers`, `status`) and when and why it was dismissed, never the
recorded values.

## Body drift

`/person/1` and `/person/2` are usually the same endpoint. Each check
derives an endpoint template from the mock's URL by value shape alone: a
path segment becomes a variable when it is all digits, a UUID, an opaque
token (at least 8 characters with more than 2 digits) or an OData-style
key such as `Orders(42)`; the first segment, the segment right after a
variable, and shapes like `api`, `v2`, `1.2` or `2026-08-19` stay
literal. An opaque token is made of letters, digits and `.`, `_`, `~`,
`%`, `-` only, so a segment with quotes, `=` or commas is never one. An
OData-style segment keeps its name and varies only the key: `Orders(1)`
and `Orders(2)` are the same endpoint, the bare collection `Orders` is
not. Traffic matches a template only on the same scheme, host and port
with the same number of path segments, so a sub-resource such as
`/person/1/addresses` matches nothing; the query string is not compared.
Only a mock whose URL condition is a literal URL gets a template; a
wildcard or regex URL feeds drift from gate failures alone. A mock with
no URL condition is matched on its **Host** field and its path and port
conditions instead: only traffic to that host and path is its endpoint.
A mock with none of these has no endpoint to speak of and gets no drift
finding.

Traffic that matches the template but is not this mock's request —
sibling ids, or exchanges that failed the relevance gate — feeds the
**body drift** finding only. It is never offered as an update, however
similar the response looks. Drift needs JSON on both sides: a mock whose
body is not JSON gets no drift finding, and non-JSON or failed responses
are left out of the samples.

Drift compares JSON key-path *presence* across up to 50 sampled
responses, never values, so volatile fields cannot false-alarm here. A
path is reported as **added** when at least 3 samples carry it and they
make up at least 20 % of the samples that carried its parent; as
**removed** when the mock has it and none of at least 5
parent-carrying samples does — a field missing from only some responses
is optionality, not removal. A sample only counts when it carried the
path's parent, so a lookup that usually returns an empty collection
cannot report `$.value[].*` as gone. Objects that look like data rather
than schema (over 100 keys, over 50 optional keys, or over 9
digit-leading keys) are reported once as an open-ended map. Paths
covered by ignore rules are dropped from the result after the
thresholds. The finding shows each path as *in n of N responses* (or *N
responses carrying its parent* when that is fewer than the sample) and
warns **Low evidence — based on N responses** below 5 samples.

Every check, the free on-demand one included, produces the drift
finding; the `advanced_staleness` gate decides only whether the
automatic scan runs, which is how findings normally arrive.

### Acting on a drift finding

The finding offers **Dismiss** and **Ignore this path** per path. Below
the paths it shows one **Representative response** — the newest sample
carrying the top added path — with that response's diff against the
mock, a **Same endpoint** line saying why the sample counts as this
mock's traffic (its URL without the query, and whether it matched the
mock's URL, the same URL shape, the mock's URL pattern, or its host and
path), a note saying which identity check it failed (a different URL on
the same template, unmet conditions, other query values, another request
body), and, when the body is still available, **Update mock from this
response** behind a confirmation, because the response answered a
different request. It updates the body, status and content type, leaves
the headers alone, and closes the finding. A sample that has aged out of
retention says so and offers nothing; **View a representative
exchange** always links to [Search](app:/search). The finding retires by
itself once ignore rules cover every path it reported.

## Accepting and ignoring

**Review N updates** counts the pending entries of the tests on the
loaded page and steps through them oldest first, so a mock with three
candidates counts three and takes three steps; the **Review** button on an entry in the expanded row
opens that one entry alone. Both open **Review Changes**, which shows
the mock's name, labels and group path, **Previous** / **Next** with a
position such as "2 of 5" (or "3 remaining" once the current entry is
settled), and ends with **All updates handled**. A resolved entry gives
up its place in the queue at once, and an entry that ignore rules
already cover is skipped when the queue reaches it. **Edit Test** is
always in the footer. Several people and assistants can work through the
updates at once; see [Reviewing together](tests.md#reviewing-together).

For an update candidate the modal starts with **Paired on:** — the
condition types the exchange satisfied (`url, method, header`), then
"identical query parameters" or "no query parameters", then which body
tier matched ("byte-identical request body", "JSON-equal request body",
"same request body structure" or "no request body") — and the **likely
volatile** chips, each a one-click test-scoped ignore; a path the mock's
or the tenant's rules already cover is not offered. Then come three
sections, each carrying a **Covered by ignore rules** chip when rules
already answer it:

- **Status Code Differs** shows *This mock records* against *Observed*.
  For a status finding an evidence line reads "In the last 24h, 14 of 60
  matching exchanges returned 201", with "Also seen: 500 x3" when more
  turned up. The answers are **Change this mock to `201`**, **Allow
  `200 and 201`** (the two are treated as one outcome from then on, and
  their responses are compared as one when they carry the same kind of
  body) and **Ignore all status changes**. Body and headers are not
  compared while the statuses differ.
- **Headers Changed** lists each added, removed or changed header with
  **Ignore** (the mock stops flagging that header, saved as a rule),
  **Ignore for all tests** (tenant admins; the rule goes on the tenant),
  and **Skip** / **Include**, which only leaves the header out of the
  next **Update mock headers** and saves nothing. A header already
  ignored is tagged *ignored (test)* or *ignored (all tests)* and offers
  **Unignore for this test** / **Unignore for all tests** instead. The
  section's own buttons are **Update mock headers** — the whole header
  set, or the diff minus the skipped ones, with the toast counting the
  skips — and **Ignore all header changes**.
- **Body Changed** shows the diff and, above it, five **Ignore Rules**
  toggles saved on the mock: **All Body Changes**, **Value Changes**,
  **Structural Changes**, **Array Changes** and **Whitespace**. They
  decide whether the section counts as covered; only **Whitespace** also
  changes the diff on screen. In a JSON diff, a changed line whose full
  path an ignored path covers is struck through and tagged *ignored*; a
  path matches from the root, so `$.time` does not cover
  `$.current.time`. Changed fields no rule covers yet are listed under
  the diff, each by its full path, as **Still changing** chips — one
  click ignores that path for the mock. Below them the mock's ignored
  paths sit as removable chips, the tenant's as read-only *all tests*
  chips, and a field takes a new path for **Ignore Path** or, for tenant
  admins, **Ignore Path for all tests**. For JSON bodies the field
  completes as you type, offering the key-paths of both bodies, changed
  ones first and ignored ones left out. Which rule the path becomes
  depends on the mock's content type, not on how it is written: an XML
  mock stores it as an XML path, a `text/*` or JavaScript mock as
  `line:N` or otherwise a regex (**Invalid regex at position …** refuses
  a bad one), and every other mock as a JSON path such as `$.timestamp`.
  **Update mock body** applies the body, content type and size.

When the exchange itself has been cleaned up the modal falls back to the
diff stored with the candidate: *Observed* reads "Unknown" and the
**Change this mock to** / **Allow** buttons are gone.

The footer holds the two candidate-wide actions:

- **Update mock with all changes** — copies status, headers (skips are
  not honoured here), body and content type from the exchange. It is
  hidden whenever part of the response was not compared — the statuses
  differ or the content-type family changed — and for drift findings,
  so it can never write back a body the modal refused to look at.
- **Dismiss** — settles the candidate with the reason "User dismissed".
  Neither the same exchange nor a later one carrying the same change is
  offered again ([Findings](#findings) says what counts as the same
  change, and how **Restore** takes a dismissal back).

The section buttons never close the modal or settle the candidate by
themselves. Once every section is accepted or covered the candidate
settles on its own — as applied when something was accepted, otherwise
as dismissed with the reason **Covered by ignore rules** — and the modal
says **Nothing left to review**.

Ignore rules are the durable answer to noise. Whatever you ignore here
lands in the mock's **Diff Ignore Rules** — the same panel the
[editor](tests.md#diff-ignore-rules) shows, with body, header and
status-code sections — or, for the tenant-wide actions, on the tenant,
where the
**Ignored header names** on the **Staleness diff ignore rules** card of
[**Auto-mock and staleness**](app:/tenants/{tenant}?tenants_tab=automock)
shows the header names every mock in the tenant disregards. The
system never writes a rule on its own.

A rule written during review would leave earlier candidates behind, so a
sweeper re-applies the current rules whenever a test's or the tenant's
ignore patterns change and at the start of every check. It dismisses
candidates whose whole diff the rules now cover, candidates whose
exchange turned out not to be a valid source (it never completed, or its
status class differs from the mock's), and drift findings whose every
path is covered. What is left in the list needs a decision from you.
