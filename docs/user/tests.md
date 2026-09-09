---
title: Tests
section: Testing
order: 20
summary: Mocks, spies and probes — the tests list, the editor, executions and version history.
verified: "0.1.0"
---

A **test** is a stored request/response pair with matching conditions and
assertions. The proxy keeps three kinds, all on the **Test Management**
page (`/tests`):

| Type      | What it does                                                                 | Runs when                                   |
|-----------|------------------------------------------------------------------------------|---------------------------------------------|
| **Mock**  | Answers a matching request from the stored response, without an upstream    | Live traffic matches its conditions         |
| **Spy**   | Forwards a matching request unchanged and checks assertions on the exchange | Live traffic matches its conditions         |
| **Probe** | Sends its own request through the proxy and checks assertions on the answer | You press **Run Probe**, or on a schedule   |

Mocks and spies are covered in detail on
[Mocks and spies](mocks.md#mock-responses). This page is about the
machinery they share.

## The tests list

The page has up to four tabs: **Mocks & Spies**, **Probes** (only when the
installation runs with `PROBES_ENABLED=true`), **Scenarios** (only with
`SCENARIOS_ENABLED=true`) and **Executions**. The header carries **Export**
(a ZIP of every test in the tenant) and **Import** — see
[Import and export](import-export.md#exporting).

The filter panel narrows the list by **Search** (name, description or
label), **Status** (Enabled / Disabled), **Priority** (High 1–50, Normal
51–150, Low >150) and, on the combined tab, **Type** (Mocks / Spies). Below
it, **View:** switches between the table and a tree grouped by label keys;
**+ Add level** adds a grouping key and **Collapse all** folds the tree.

The table columns are **Name / Description**, **Type**, **Priority**,
**Executions** (how many times the test has run) and **Status**. Clicking
the **Enabled** / **Disabled** pill toggles the test. Two badges can sit next
to the name:

- **Update** — the staleness check found newer traffic that differs from the
  stored response ([Test staleness](staleness.md#findings)).
- **Error** / **Failed** — the last execution did not pass; click it to open
  that execution.

**Review N updates** and **Review N failures** step through those tests one
at a time. Each row expands into **Test Details** with the test **ID**, its
**Match Conditions** and any **Updates Available**. The row actions are
**Enable** / **Disable**, **Edit**, **History** (gated by `version_history`),
**Run Probe** (probes), **Delete**, **Add to Scenario** (when scenarios are
enabled) and, on mocks, **Check Staleness**.

Priority decides which test wins when several match: lower numbers are
checked first, and only enabled tests take part. Two tests with identical
conditions can never both match — the compile dialog warns about such
groups.

### Compiled matching [pro]

Mocks and spies compile the way routing rules do, and they share the gate:
the `compiled_rules` licensing feature covers both. Without it a tenant stays
on the interpreted matcher, which is the default and needs no configuration.

With the gate on, a row above the list carries one line per test type —
**Compile Mocks** and **Compile Spies**, each with its own version selector.
Compiling turns that type's tests into a native matching module in which each
test is a function clause, so matching costs the same whether the first test
or the hundredth answers; conditions a clause head cannot express are checked
in the clause body by the interpreted matcher's own code, so both modes agree.

**Compile Mocks** / **Compile Spies** opens the compile dialog:

| Option | What it does |
|---|---|
| **Version name** | An optional label, e.g. `release-candidate` |
| **Include disabled tests** | Keeps disabled tests in the module so they can be re-enabled without recompiling. Unchecked, the module is leaner but re-enabling needs a new version |
| **Static version (no runtime toggling)** | Compiles the enable/disable check out entirely for the fastest matching. Only currently-enabled tests go in, and enabling or disabling one later has no effect on this version until you recompile. It ANDs **Include disabled tests** away, so that control is disabled rather than left looking effective |
| **Test scope** | **All tests**, or **Selected tests** filtered by name |

The dialog also warns when several tests share identical match conditions:
only the first of each group (by priority, then creation order) can ever
match, in compiled and interpreted matching alike, so the rest are dead
weight until it is disabled.

Each type's selector lists its versions; **None (Interpreted)** returns to
the interpreted matcher. **Activate** makes the selected version live,
**Source** downloads the generated Elixir and the trash button deletes a
version. A shared status line below the two rows reports the last compile,
including a failure. The **Mode** column on the Executions tab shows which
path actually answered a request.

## Creating a test from an exchange

The quickest way to a test is a recorded exchange. Open one on the
monitor's HTTP tab or in Search and use **Create Mock**, **Create Spy** or
**Create Probe** (the last only when probes are enabled). The editor opens
pre-filled from the exchange:

- **Conditions** — the request method, the URL, a `REACTIVE-PROXY-TEST-ID`
  header and every other `reactive-proxy-*` header the request carried.
  If the recorded request already had a test-id header its value is
  adopted, so the test matches the traffic it came from; otherwise an id is
  generated as a suggestion. Probes get no conditions — they are not
  matched against traffic.
- **Response** — for a mock, the recorded status, headers and body. A
  response the recorder decompressed is stored as plain text and the
  original coding is remembered so the mock can be re-compressed when
  served ([Compressed bodies](mocks.md#compressed-bodies)).
- **Assertions** — a probe asserts the recorded status code, so it is
  runnable the moment it exists. Mocks and spies start with none.
- **Target** — a probe's **Target URL** and **HTTP Method** are the
  recorded ones.

The exchange stays linked as the test's source (**Linked Exchange** in the
editor), and a snapshot of it is stored on the test so staleness checks and
**Repopulate** keep working after the exchange itself has been cleaned up.
The same builder serves the JSON:API action
`POST /tenants/:tenant_id/tests/from-exchange` and the MCP tool
`create_test_from_exchange`, so all four surfaces produce the same test.

## Creating tests with headers

A client can build tests out of its own traffic without touching the UI:
send a control header with a normal request and the proxy forwards it as
usual, then turns the real exchange into a test. Point a test suite or a
crawl at the proxy once and it writes the mocks for everything it touched.

Every control header needs `REACTIVE-PROXY-TEST-ID` alongside it — that id
names the test being written, and later selects it. The three actions are
switched per tenant under [Testing](tenant-settings.md#testing) and are all
on by default:

| Header | Value | What happens |
|---|---|---|
| `REACTIVE-PROXY-TEST-CREATE` | `true`, `mock`, `spy` or `mock,spy` | Creates a test of each named type from the exchange (`true` means `mock`) |
| `REACTIVE-PROXY-TEST-UPDATE` | same | Re-baselines the existing test from the exchange |
| `REACTIVE-PROXY-TEST-DELETE` | same | Deletes the test |

CREATE is idempotent: if the request already matches an existing test — by
the full matching logic, not just the URL — it is skipped. A crawl can
therefore be re-run to pick up new endpoints without duplicating what it
recorded last time.

These narrow what a session records:

| Header | Effect |
|---|---|
| `REACTIVE-PROXY-TEST-CREATE-INCLUDE-URL` | Regex; create only for matching URLs |
| `REACTIVE-PROXY-TEST-CREATE-EXCLUDE-URL` | Regex; skip matching URLs — wins over include |
| `REACTIVE-PROXY-TEST-CREATE-MAX-DEPTH` | Skip calls nested deeper than this |
| `REACTIVE-PROXY-TEST-MOCK-URL` / `-SPY-URL` | Regexes deciding, per URL, which of the two a `mock,spy` request creates. A mock match wins |
| `REACTIVE-PROXY-TEST-SPY-SEQ` | Comma-separated `REACTIVE-PROXY-TEST-SEQ` values whose calls become spies; `null` matches the entry request |
| `REACTIVE-PROXY-TEST-DELAY` | `real` to mirror the upstream's response time, or milliseconds |
| `REACTIVE-PROXY-TEST-LABELS` | Comma-separated `key:value` labels. Any other `REACTIVE-PROXY-*` header becomes a label too |
| `REACTIVE-PROXY-TEST-ASSERT-REQUEST-BODY` | `off`, `presence` or `equals` — how much of the request body the generated assertion pins |

When a spy runs, the proxy adds its verdict to the response, which is what
lets a suite assert without reading the dashboard:
`REACTIVE-PROXY-TEST-EXECUTED: true`, `-TYPE: spy`, `-ID`, `-RESULT:
success | failure`, the `-SEQ` if the request carried one, and
`-FAILURE-REASON` on a failure.


## The test editor

The editor opens as a full-screen modal titled **Create New Mock**, **Edit
Spy**, and so on. The left column holds the identity and matching fields:

| Field                  | Notes                                                                                   |
|------------------------|-----------------------------------------------------------------------------------------|
| **Test ID**            | The value clients send in `REACTIVE-PROXY-TEST-ID` to address this test directly        |
| **Linked Exchange**    | Paste an exchange id and **Update** to relink; **Clear** to detach                      |
| **Environment**        | Which environment's variables substitute `{{NAME}}` placeholders (gated by `variables`) |
| **Name**, **Description** | Free text; the name is what executions and exports show                              |
| **Priority**           | Default 100; lower wins                                                                 |
| **Enabled**            | Disabled tests never match and never run                                                |
| Labels                 | **Key** / **Value** pairs; the list can group and filter by them                         |

**Match Conditions** (mocks and spies) are added from the **Add
condition...** picker: **URL Pattern**, **Host Pattern**, **Path Pattern**,
**Method**, **Protocol**, **Header**, **Query Parameter**, **Port**,
**Client IP**, **Request Body**, **Request Body JSON** (a JSON path, with an
optional expected value) and **Request Body XML** (an XPath). Text
conditions take an operator such as equals or regex; URL patterns accept
`*` wildcards. Every enabled condition must hold. Values may contain
`{{VARIABLE}}` placeholders.

A probe shows **Request Configuration** instead: **Target URL**, **HTTP
Method** (GET, POST, PUT, PATCH, DELETE), **Timeout (ms)** (default 30000),
**Request Body**, **Request Headers** and **Query Parameters**.

The middle column is **Mock Response** for a mock — **Status Code**,
**Response Delay (ms)**, **Serve compressed as**, **Response Headers** and
**Response Body**, with **Repopulate** to reload them from the linked
exchange — or **Response Assertions** for the other types. Mocks and spies
also get **Request Assertions**. Assertions form a tree of groups combined
with AND / OR, optionally negated, and evaluate these types:

```json
{
  "combinator": "and",
  "assertions": [
    {"type": "status_code", "operator": "one_of", "value": [200, 201]},
    {"type": "response_header", "operator": "equals",
     "header_name": "content-type", "value": "application/json"},
    {"type": "response_time", "operator": "less_than", "value": 500}
  ]
}
```

Types: `status_code` (equals, not_equals, one_of, in_range),
`response_header`, `response_body`, `response_time`, `request_method`,
`request_header`, `request_query`, `request_body`. A disabled assertion or
group is skipped; an empty group passes.

An existing mock also has a **Diff Ignore Rules** panel — **Body Ignore
Rules**, **Header Ignore Rules** and **Status Code Ignore Rules** — which
tell the staleness check which differences to disregard
([Accepting and ignoring](staleness.md#accepting-and-ignoring)).

**Create Test** / **Update Test** saves. A saved change applies to the next
matching request; the matcher's per-tenant cache is invalidated on write.

## Executions

Every run of a test is recorded as an execution: a mock answering, a spy
evaluating its assertions after the upstream replied, or a probe
completing. The **Executions** tab lists them live (**Pause** / **Resume**
stops the stream while you read) with filters **Test Name**, **Result**
(Success, Failure, Error, Timeout), **Type** (Mock, Spy, Probe) and **Time
Range**, including a custom **From Date** / **To Date**.

| Column       | Meaning                                                                         |
|--------------|---------------------------------------------------------------------------------|
| **Time**     | When the execution was recorded                                                 |
| **Test**     | The test's name                                                                 |
| **Type**     | Mock, Spy or Probe                                                              |
| **Result**   | `success`, `failure` (an assertion did not hold), `error`, `timeout`            |
| **Mode**     | Compiled (with the version) or Interpreted matching                             |
| **Duration** | Matching plus execution time; a mock's configured delay is shown separately     |

Expanding a row shows **Test Information** (including whether the test was
matched by header or by conditions), the **Failure Reason**, **Timing**, the
**Request** and **Response** snapshots and **Assertion Results** with
expected and actual values. Probe executions also record whether they were
triggered manually or by the scheduler, and the variables that were
substituted.

Executions are kept for the tenant's `test_executions_retention` period
([Retention](tenant-settings.md#retention)) and are readable over JSON:API at
`/tenants/:tenant_id/test-executions`.

## History

With the `version_history` gate every save of a test is kept as a version.
**History** on a row (or `/tests/<id>/history`) opens the **Version
History** modal; the editor has the same panel behind its **History**
toggle. Each entry shows who changed what. Select two entries and **Compare
Selected** to diff them; **Restore this version** writes the old values back
as a new version, so nothing is lost and the restore itself is recorded.
Only the fields that changed are stored per version, and the staleness
bookkeeping the checker writes does not create versions.

## Screenshots

![Tests list](images/tests-list-light.png#gh-light-mode-only)
![Tests list](images/tests-list-dark.png#gh-dark-mode-only)

![Test editor](images/test-editor-light.png#gh-light-mode-only)
![Test editor](images/test-editor-dark.png#gh-dark-mode-only)

![Test executions](images/test-executions-light.png#gh-light-mode-only)
![Test executions](images/test-executions-dark.png#gh-dark-mode-only)
