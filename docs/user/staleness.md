---
title: Test staleness
section: Testing
order: 22
summary: How the proxy notices that a mock no longer matches what the upstream returns, and what to do about it.
verified: "0.1.0"
---

A mock freezes an upstream response. The upstream moves on. Staleness
detection compares each enabled mock with the recorded traffic that has
gone through the proxy since, and puts what it finds in the mock's
**Updates Available** queue on the [tests list](tests.md#the-tests-list),
where the **Update** badge and **Review N updates** point at it.

## Findings

A check looks at HTTP exchanges from the last `staleness_window_hours`
(default 24) that were *not* answered by a mock, in the same tenant with the
same method. It runs in two ways:

- **Check Staleness** on a mock's row enqueues a check for that one test
  right away. This works on every installation (`test_staleness` is a free
  gate).
- An hourly scan re-checks every enabled mock on its own — see
  [Automatic scanning](#automatic-scanning) below, which is licensed.

Before an exchange may be offered as an update it has to pass the
**relevance gate**: the mock's own enabled conditions are replayed against
the recorded request, the URL (or url condition) and method must agree, the
query string must be equal by key and value, and for body-carrying methods
the request body must be the same request — byte-equal, JSON-equal or at
least the same JSON key structure. A request whose body was not stored can
never become an update. The `REACTIVE-PROXY-TEST-ID` condition is read with
one nuance: an id the mock *generated* at creation is satisfied by traffic
that carries no test id at all, an id it *adopted* from the source request
is enforced as written.

One check can leave four kinds of entry in the queue:

| Entry                     | Meaning                                                                                              | Can update the mock |
|---------------------------|------------------------------------------------------------------------------------------------------|---------------------|
| Update candidate          | The same request now gets a different response; the diff is shown                                    | Yes                 |
| Status finding            | Traffic in the same status class keeps returning another status (`200` recorded, `201` seen 14 of 60) | No — asks a question |
| Content-type finding      | The endpoint answers with a different content-type family; bodies are not compared across families   | No                  |
| Body drift finding        | Same-endpoint traffic that is *not* this request carries a different JSON shape                      | No                  |

Candidates are ordered by a similarity score and capped at
`staleness_sample_size` (default 10) per check; a mock with
`staleness_max_pending_candidates` (default 10) pending entries is skipped
until you clear some. Fields whose values differ *between the live
responses themselves* — request ids, timestamps, counters — are volatile,
not stale: a candidate made only of volatile differences is not created,
and a mixed one flags those paths as **likely volatile** in the review.

### Automatic scanning [pro]

An hourly cron tick (`TEST_STALENESS_CRON` overrides `0 * * * *`) fans out
one job per tenant, and each job re-checks every enabled mock that has not
been checked within `staleness_check_interval_hours` (default 4), so
staleness surfaces without anyone pressing a button.

The scan and the tuning of the five `staleness_*` settings are both gated by
`advanced_staleness`. Without it the tick logs that scanning is not licensed
and does nothing; checks still run whenever you press **Check Staleness**,
and they use the default tuning.

The five settings live on the tenant's Testing settings as **Staleness
Sample Size**, **Staleness Similarity Threshold**, **Staleness Lookback
Window**, **Staleness Check Interval** and **Staleness Max Pending
Candidates** ([Testing](tenant-settings.md#testing)). They govern every
check, licensed or not — the gate is on changing them away from the
defaults, and the fields are hidden without it.

## Body drift

`/person/1` and `/person/2` are usually the same endpoint. Each check
derives an endpoint template from the mock's URL by value shape alone: a
path segment becomes a variable when it is all digits, a UUID or an opaque
token (at least 8 characters with more than 2 digits); the first segment,
segments next to another variable, and shapes like `api`, `v2`, `1.2` or
`2026-08-19` stay literal. Traffic that matches the template but is not
this mock's request — sibling ids, or exchanges that failed the relevance
gate — feeds the **body drift** finding only. It is never offered as an
update, however similar the response looks.

Drift compares JSON key-path *presence* across up to 50 sampled responses,
never values, so volatile fields cannot false-alarm here. A path is
reported as **added** when at least 3 samples carry it and they make up at
least 20 % of the window; as **removed** when the mock has it and none of
at least 5 samples does — a field missing from only some responses is
optionality, not removal. A sample only counts when it carried the path's
parent, so a lookup that usually returns an empty collection cannot report
`$.value[].*` as gone. Objects that look like data rather than schema (over
100 keys, over 50 optional keys, or over 9 digit-leading keys) are reported
as one guarded path. Paths already covered by ignore rules are excluded
before the thresholds. The finding shows *n of N sampled* per path and says
so prominently below 5 samples.

In this build every check, including the free on-demand one, produces the
drift finding; what the `advanced_staleness` gate decides is whether the
automated scan runs at all, which is how findings normally arrive.

The finding offers **Dismiss** and per-path ignore shortcuts. Opening one
of its sampled responses shows that response's diff against the mock and,
when the body is available, **Update mock from this response** — behind a
confirmation, because the response answered a different request. It
updates the body, status and content type and leaves the headers alone.
The finding retires by itself once ignore rules cover every path it
reported.

## Accepting and ignoring

**Review N updates** (or the entry in the expanded row) opens **Review
Changes**. For an update candidate it shows the pairing explanation —
which conditions the exchange satisfied, whether the query and body were
identical, the score breakdown — and the status, header and body diffs.
The actions are scoped so that nothing is applied by accident:

- **Update mock with all changes** — rewrites status, headers and body from
  the exchange. Hidden whenever part of the candidate has already been
  resolved.
- **Update mock body** / **Update mock headers** — one part only. In the
  headers section a single header can be skipped for this apply (nothing is
  saved) or ignored permanently.
- **Dismiss** — drops the candidate; it does not come back for the same
  diff.
- **Change this mock to `<status>`**, **Allow `<codes>`**, **Ignore all
  status changes** — the three answers to a status finding. Until it is
  answered, exchanges with the other status contribute no body or header
  candidates.

Ignore rules are the durable answer to noise. **Ignore Path** on a body
path writes it into the mock's **Diff Ignore Rules** (JSON or XML path,
`line:5` or a `^regex` for text bodies) — the same panel the
[editor](tests.md#the-test-editor) shows, with body, header and status-code
sections. A tenant admin also gets **Ignore Path for all tests** (and the
matching action on a header), which writes the rule on the tenant instead;
the tenant's **Ignored Diff Headers** setting shows the header names every
mock in the tenant disregards. The
**likely volatile** flags are suggestions with the same one-click ignore;
the system never writes a rule on its own.

A rule written during review would leave earlier candidates behind, so a
sweeper re-applies the current rules whenever a test's or the tenant's
ignore patterns change and at the start of every check. It dismisses
candidates whose whole diff the rules now cover, candidates whose exchange
is no longer a valid source, and drift findings whose every path is
covered. What is left in the queue needs a decision from you.

## Screenshots

![Staleness findings](images/staleness-findings-light.png#gh-light-mode-only)
![Staleness findings](images/staleness-findings-dark.png#gh-dark-mode-only)
