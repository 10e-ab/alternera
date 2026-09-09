---
title: Mocks and spies
section: Traffic control
order: 11
summary: Answer matching requests from a stored response, or let them through and record what was sent.
verified: "0.1.0"
---

A **mock** answers a matching request from a stored response without
contacting the upstream. A **spy** lets the request through unchanged
and records an execution, with assertions on what the client sent. Both
are tests of type mock or spy and live on the **Mocks & Spies** tab of
the Tests page.

## Mock responses

### The list

The tab's filter panel takes a free-text **Search** (name, description
or label), **Status** (Enabled or Disabled), **Priority** (High 1–50,
Normal 51–150, Low above 150) and **Type** (Mocks or Spies). The table
shows **Name / Description**, **Type**, **Priority**, **Executions** (how
often the test matched) and **Status**, which toggles the test when
clicked. The **Tree** view groups tests by label keys, as the
[rules list](writing-rules.md#the-rules-list) does.

Expanding a row shows the test's **ID**, labels and **Match
Conditions**, plus any pending update from the
[staleness checker](staleness.md#findings) with a **Review** button. The
**Actions** menu offers **Edit**, **History**, **Delete**, **Add to
Scenario** and **Check Staleness**.

### How a request is matched

A mock matches on its conditions. The editor offers URL Pattern, Host
Pattern, Path Pattern, Method, Protocol, Header, Query Parameter, Port,
Client IP, Request Body, Request Body JSON and Request Body XML; every
enabled condition must hold. Condition values may contain
[variables](variables-and-auth-profiles.md#variables) written as
`{{NAME}}`.

Enabled tests are tried in **Priority** order (lowest number first,
then creation order) and the first match wins. Matching runs after
[routing rules](writing-rules.md#order-and-versions), so a rule that
rewrites the host changes what the mock sees. When the tenant has
compiled tests active, the same conditions are matched by a generated
module and fall back to the interpreted matcher otherwise.

A client can also select a mock explicitly with the
`REACTIVE-PROXY-TEST-ID` header, and can create, update or delete mocks
from live traffic with `REACTIVE-PROXY-TEST-CREATE`,
`REACTIVE-PROXY-TEST-UPDATE` and `REACTIVE-PROXY-TEST-DELETE` (value
`mock`, `spy` or `mock,spy`). Each of those is switched per tenant under
[Testing](tenant-settings.md#testing).

### What is served

The **Mock Response** section of the editor holds the status code, the
response headers and the **Response Body**. Two more fields shape the
answer:

- **Response Delay (ms)** — 0 to 60000; the proxy waits this long before
  answering.
- **Serve compressed as** — see [Compressed bodies](#compressed-bodies).

The body is stored inline up to 64 KB and on disk above that; the editor
shows a **Stored as file** badge and a preview of the head of a
file-backed body. An **Environment** picker, present when variables are
licensed, chooses whose variables resolve in the test's conditions and
assertions.

A mock-served exchange is recorded like any other, so it appears in the
[monitor](recording.md#the-http-tab) and the mock's execution on the
Tests page's [Executions](tests.md#executions) tab.

## Compressed bodies

A mock created from a recorded exchange stores the body as the recorder
kept it. With response decompression on (the default) that is plaintext:
the recorder inflated the origin's `gzip`, `deflate`, `br` or `zstd`
body before storing it, and the mock drops the recorded
`content-encoding` header so the plaintext is not mislabelled.

To keep the wire framing the origin used, the mock remembers the coding
in **Serve compressed as**, prefilled at creation from the recorded
header. The choices are the four codings, **Not compressed**, and
**Negotiate with client**.

| Setting               | What the client gets                                        |
|-----------------------|-------------------------------------------------------------|
| Not compressed        | The body as stored, no `content-encoding`                   |
| gzip / br / zstd / deflate | Re-compressed with that coding when the request's `Accept-Encoding` accepts it; otherwise as stored |
| Negotiate with client | The client's preferred coding among the four, by its `q` weights; ties go to gzip |

A request without `Accept-Encoding` (curl without `--compressed`) is
answered uncompressed either way. The compressed bytes are computed once
per test version and coding and cached; the stored body stays plaintext,
so editing, diffing and staleness checks are unaffected. A mock whose
exchange was recorded with decompression off already holds compressed
bytes and keeps its header; leave the field empty for it.

## Downloading and uploading bodies

For a file-backed body the editor shows only the first part of the
file, with a note of how much is shown, or **Binary content — no preview
available** for a binary body. **Download** fetches the whole stored
file; it is served from disk through `/tests/<id>/response-body` and
needs your session, so the link works only while you are signed in to a
tenant that owns the test.

To change the body:

- **Replace body** opens a text area. Leaving it empty keeps the stored
  file; anything you type replaces it on save. A replacement over the
  inline threshold is written to a new file.
- **Upload file as body** takes a file of up to 100 MB, chosen or
  dropped onto the editor. It uploads at once and shows **ready —
  replaces the body on save**; the body is replaced only when you save,
  and the file's content type becomes the response content type when the
  test has none. One file at a time; a rejected file (too large, or a
  second one) is dropped with a message.

An uploaded file wins over both the stored file and text typed under
**Replace body**.

## Spies

A spy never answers. When a request matches a spy's conditions it is
forwarded unchanged, and once the response has arrived an execution is
written with the request the client sent, the response the upstream
returned and the result of the spy's **Request Assertions** — method,
headers, query and body checks with AND/OR groups, edited in their own
panel. Assertion values may use `{{NAME}}` variables, which are substituted
from the test's environment when the `variables` feature is licensed;
without it the placeholder is left as written.

Use a spy when you want to verify what a client sends to a real upstream
— that a header is present, that a JSON field has the expected value —
without taking the upstream out of the loop. Spy executions show on the
[Executions](tests.md#executions) tab with the matched conditions and
each assertion's outcome.

Spies can be created from traffic like mocks: `REACTIVE-PROXY-TEST-CREATE:
spy` creates one from the next exchange, and `REACTIVE-PROXY-TEST-SPY-URL`
and `REACTIVE-PROXY-TEST-MOCK-URL` hold regexes that decide, per URL,
which of the two a `mock,spy` request creates.

## Screenshots

![Mocks spies](images/mocks-spies-light.png#gh-light-mode-only)
![Mocks spies](images/mocks-spies-dark.png#gh-dark-mode-only)
