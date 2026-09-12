---
title: Writing rules
section: Traffic control
order: 10
summary: Match requests by host and conditions, then rewrite them before they reach the upstream.
verified: "0.1.0"
---

A **routing rule** pairs a host pattern and a set of conditions with a
list of transformations. When a request matches, the transformations run
before the request is forwarded; response transformations run on the
upstream's headers on the way back. A rule never answers a request
itself — for that, use a [mock](mocks.md#mock-responses). Rules are
evaluated before mock and spy matching, so a rule that rewrites the host
or path changes what a mock sees.

## Conditions

Every rule has a **Host Pattern** (required) and any number of match
conditions; all must hold. The host pattern is compared
case-insensitively against the request host without its port:

| Pattern                   | Matches                                    |
|---------------------------|--------------------------------------------|
| `api.example.com`         | Exactly that host                          |
| `*.example.com`           | `*` stands for any run of characters       |
| `^api-\d+\.example\.com$` | A pattern starting with `^` is a regex     |
| `api.example.com:8443`    | The host, and only requests on port 8443   |

| Condition        | What it compares                                                     |
|------------------|----------------------------------------------------------------------|
| Path Pattern     | The path, with Equals, Starts with, Contains or Regex; leading slashes are ignored for the first two |
| Method           | One HTTP method (GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS)       |
| Protocol         | HTTP or HTTPS                                                        |
| Headers          | A header name; a trailing `*` matches a name prefix                  |
| Query Parameters | A query parameter name                                               |
| Port             | The request port                                                     |
| Client IP        | The client address with Equals, Starts with, Contains, Regex or In List (comma-separated) |

Headers and Query Parameters conditions test presence only: the header
or parameter has to be there, whatever its value. A condition on the
value itself (`equals` with a `value`) can be written through the API or
an import, and the editor keeps it when you save the rule again.

Conditions see the request as earlier rules left it, so a rule with
**Continue Processing** can feed a later one.

## Actions

**Request transformations** change the request before it is forwarded:

| Transformation      | Fields                                                      |
|---------------------|-------------------------------------------------------------|
| Protocol Rewrite    | Target protocol HTTP or HTTPS                               |
| Host Rewrite        | **Target host**, e.g. `localhost:8089`; one per rule         |
| Header Manipulation | **Add Headers** and **Modify Headers** (JSON objects), **Remove Headers** (comma-separated) |
| Path Transformation | **New path** — the path is replaced by this literal value    |
| Query Parameters    | Add, modify and remove query parameters, like headers        |

**Response transformations** offer Header Manipulation only, applied to
the header list as it arrives so duplicate headers such as `Set-Cookie`
survive.

**Configuration Overrides** replace three tenant settings for the
requests a rule matches. They need the `rule_overrides` licence feature;
without it the fields are shown disabled, and an override already saved
on a rule is kept but never applied. **Retry Policy** replaces the
tenant's retry policy for a request the upstream received but did not
answer (a timeout or a dropped connection on the response): **Disabled**
never re-sends, **Safe** re-sends GET, HEAD, OPTIONS and TRACE,
**Idempotent** adds PUT and DELETE, **All Methods** re-sends anything. A
request whose body has already been sent upstream is never re-sent under
any policy. **Timeout (milliseconds)**, from 1000 to 600000, replaces the
tenant's read timeout for that request: the wait for the upstream's
response head, the gap allowed between response chunks, and the idle
window of the request-body floor. On HTTP/2 it bounds the request-body
floor and a bridged stream's idle guard only. **Protocol Preference**
replaces the tenant's outbound protocol preference: **HTTP/2** sends an
HTTP/1.1 request upstream over HTTP/2 through the bridge, **HTTP/1.1**
keeps or bridges to HTTP/1.1. It never enables a protocol the tenant's
allowed outbound protocols exclude, and the tenant's bridging control
still applies. **Use Tenant Default** leaves the tenant setting in force.
When several rules of a continue cascade set the same override, the first
matched rule's value wins, key by key. A tenant running compiled rules
must recompile before an override takes effect. The rule list shows each
override as a badge, and the Executions tab lists the overrides a rule
contributed to each request.

## A rule as the engine sees it

In the default *interpreted* mode the engine keeps each tenant's enabled
rules in an in-memory cache and walks them in priority order for every
request whose host matches at least one host pattern. Saving, enabling or
disabling a rule clears the cache, so a change applies to the next
request without a restart.

Compiling rules is gated by the `compiled_rules` licensing feature; without
it a tenant stays on the interpreted matcher, which is the default and needs
no configuration. The rest of this section describes what compilation adds.

With compiled rules the same rules become one module per version. Each
rule is a function clause whose head carries what the matcher can prove
up front — the downcased host, the port, the path and the method — and
the runtime builds a decision tree, so matching costs the same whether
the first rule or the last one fires:

```elixir
defmodule ReactiveProxy.CompiledRules.Tenant42_v3 do
  defp do_match("GET", "v1/status", "api.example.com", _port, _request) do
    {:match, %{rule_id: "…", priority: 10, continue: false,
               request_transformations: [%{"type" => "headers", "add" => %{"X-Env" => "staging"}}]}}
  end

  defp do_match(_method, _path, _host, _port, _request), do: nil
end
```

Conditions a clause head cannot express stay in the clause body and are
checked by the interpreted matcher's code, so both modes agree.

## Order and versions

Rules are sorted by **Priority**, lowest number first. The first rule
that matches applies its transformations and, unless it has **Continue
Processing** on, ends the evaluation. With Continue on, the transformed
request is matched against the remaining rules, and every rule that
fired is listed on the exchange.

```mermaid
flowchart LR
  A[Request] --> B{Host matches any rule?}
  B -- no --> F[Forward]
  B -- yes --> C[Next rule by priority]
  C --> D{Conditions hold?}
  D -- no --> C
  D -- yes --> E[Apply transformations]
  E --> G{Continue?}
  G -- no --> F
  G -- yes --> C
```

Every save records a version of the rule. With the `version_history`
feature licensed, the editor shows a **History** button for an existing
rule, from which an earlier version can be inspected and restored.
Compiled rule sets are versioned separately — see below.

## The rules list

The **Rules** tab of the Routing Rules page lists the tenant's rules.
The filter panel narrows them by **Name/Description**, **Pattern**,
**Status** and **Continue**; **New Rule** opens the editor; **Export**
downloads the rules as YAML and **Import** leads to the
[import page](import-export.md#importing).

**Table** shows **Name / Description** (with badges for configuration
overrides), **Pattern**, **Priority**, **Status** — **Enabled** or
**Disabled**, click to toggle — and **Continue** (**Continue** or
**Terminal**). **Tree** groups rules by the label keys you pick; a label
in the tree filters the list to rules carrying it.

Expanding a row shows the rule's details and an **Actions** menu:
**Enable**/**Disable**, **Test Rule**, **Edit**, **Delete**. **Test
Rule** runs the engine against a request you type in and shows the
original request, the transformed request and the transformations
applied, without sending anything. A disabled rule is skipped by the
interpreted engine at once; a compiled version keeps it until recompiled.

## The rule editor

**New Rule** and **Edit** open the editor at `/routing-rules/new` and
`/routing-rules/<id>/edit`. On the left: **Name** (unique within the
tenant), **Description (Optional)**, **Host Pattern**, **Priority (lower
= higher priority)** from 1 to 1000 (default 100), **Enabled**,
**Continue Processing**, **Labels** (key, value, **Add**) and **Match
Conditions**, added from **Add condition...**. On the right:
**Configuration Overrides (Optional)**, **Request Transformations** and
**Response Transformations**, each added from a drop-down. Header and
query manipulations take JSON such as `{"X-Env": "staging"}` for add
and modify and a comma-separated list for remove.

**Save** validates the rule and clears the tenant's rule cache. A problem
— a duplicate name, a second host rewrite — is shown above the form and
nothing is saved.

## Executions

The **Executions** tab lists one row per rule that fired on a request.
In interpreted mode every firing is recorded; a compiled version records
them only when compiled with **Record rule execution**.

| Column      | Meaning                                                      |
|-------------|--------------------------------------------------------------|
| Timestamp, Rule, Host, Method, Path | From the original request            |
| Status      | **Success**, or **Failed** with the error in the tooltip     |
| Mode        | Interpreted, or compiled with the version number             |
| Engine time | The whole evaluation's time, repeated on every row of a cascade |

Filters: **Rule Name**, **Host** and **Path** (a `|` separates
alternatives), **Exchange ID**, **Status**, **Time Range**. Rows stream
in live and the list can be paused. An expanded row shows the
**Original URL** and **Transformed URL**, the execution details and any
**Execution Error**; **View Exchange** opens the exchange in
[search](search.md#simple-search) and **Edit Rule** opens the editor.

## Compilation status [pro]

With the `compiled_rules` feature licensed, a tenant admin or super
admin sees a compilation bar above the list. **Compile Rules** opens
**Compilation Options**: **Version Name**, **Record rule execution**
(write Executions rows), **Record HTTP exchanges** (shown as the
**Recording** badge; the streaming forwarders record according to the
tenant's recording settings regardless) and **Enable debug mode**.

### Compiling a version

Compiling takes the tenant's enabled rules and stores a new version with
its bytecode and source. Nothing changes for live traffic yet: a fresh
version is inert until it is activated, so compiling is always safe to do
on a running tenant.

### Selecting a version

The version picker lists every version, plus **None (Use Interpreted)**,
which returns the tenant to the interpreted matcher. Selecting one does
not switch to it — **Activate** does. **Source** downloads the generated
Elixir for the selected version, and the trash button deletes it.
Activating is how you roll back too: pick the previous version and
activate it.

Badges show the state: **Active**, **Metrics**, **Recording**, **Debug**
or **No Recording** for the selected version; **Last compile failed**;
and **Rules changed** when a rule was saved after the active version
was compiled — that version keeps serving the old rules until you
recompile. **Last compiled** shows the time of the last success. On a
multi-instance installation another node picks up an activation within
a few minutes, through its own cache, rather than at once.

Which version a given client gets can also be pinned per proxy user — see
[Pinning a version to one proxy user](members-and-proxy-users.md#pinning-a-version-to-one-proxy-user).

## Screenshots

![Rules list](images/rules-list-light.png#gh-light-mode-only)
![Rules list](images/rules-list-dark.png#gh-dark-mode-only)

![Rule editor](images/rule-editor-light.png#gh-light-mode-only)
![Rule editor](images/rule-editor-dark.png#gh-dark-mode-only)

![Rules executions](images/rules-executions-light.png#gh-light-mode-only)
![Rules executions](images/rules-executions-dark.png#gh-dark-mode-only)
