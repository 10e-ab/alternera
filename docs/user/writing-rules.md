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
upstream's response on the way back. A rule never answers a request
itself — for that, use a [mock](mocks.md#mock-responses). Rules are
evaluated before mock and spy matching, so a rule that rewrites the host
or path changes what a mock sees.

## Walkthrough: add a header for one host

1. Open [**New Rule**](app:/routing-rules/new). Give it a **Name** and
   the **Host Pattern** `api.example.com`.
2. Under **Request Transformations** pick **Header Manipulation** and
   put `{"X-Env": "staging"}` in **Add Headers**. The value must be a
   JSON object: anything else is stored as an empty one without a
   warning.
3. **Create Rule**, then expand the rule in the
   [list](app:/routing-rules?rules_tab=rules) and check that the
   transformation shows the header.
4. On a tenant with a compiled rule version active, compile and activate
   a new version; interpreted tenants pick the rule up on the next
   request ([compilation status](#compilation-status)).
5. Press **Test Rule** and run the pre-filled request: **Transformations
   Applied** should name `X-Env` ([the rule tester](#the-rule-tester)).
   The tester runs in the tenant's current mode, which is why it comes
   after the compile.
6. Send a real request through the proxy. The exchange's **Rules** badge
   on the monitor's [HTTP](app:/monitor?monitor_tab=http) tab opens the
   firing, which is also listed under [Executions](#executions).

## Conditions

Every rule has a **Host Pattern** (required) and any number of match
conditions; all must hold. The host pattern is compared
case-insensitively against the request host without its port:

| Pattern                   | Matches                                    |
|---------------------------|--------------------------------------------|
| `api.example.com`         | Exactly that host                          |
| `*.example.com`           | `*` stands for any run of characters       |
| `^api-\d+\.example\.com$` | A pattern starting with `^` is a regex; one that does not compile is treated as a wildcard pattern |
| `api.example.com:8443`    | The host, and only requests on port 8443; works with wildcard and regex patterns too |

The [editor](app:/routing-rules/new) offers eleven condition types:

| Condition        | What it compares                                                     |
|------------------|----------------------------------------------------------------------|
| Path Pattern     | The path, with **Equals**, **Starts with**, **Contains** or **Regex**. Equals and Starts with ignore leading slashes; Contains is a substring test; Regex matches anywhere in the path unless you anchor it. A regex that needs too much work on a value, here or in any other condition, counts as no match and is logged |
| Method           | One HTTP method (GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS)       |
| Protocol         | HTTP or HTTPS                                                        |
| Headers          | A header name, compared case-insensitively; a trailing `*` matches a name prefix |
| Query Parameters | A query parameter name, exactly                                      |
| Port             | The request port                                                     |
| Client IP        | The client address with **Equals**, **Starts with**, **Contains**, **Regex** or **In List** (comma-separated, each entry an exact address) |
| Proxy User       | The [proxy user](members-and-proxy-users.md#proxy-users) the request authenticated as, picked from a list. A request that authenticated as none (reverse proxy traffic, a replay) never matches. The rules list names the user by id |
| Request Body     | The request body with **Contains**, **Equals** or **Regex** (see [Body conditions](#body-conditions)) |
| Request Body JSON | A JSON path into the body, e.g. `$.order.kind`, and an expected value; no value tests that the path exists |
| Request Body XML | An XPath into the body, e.g. `//kind`, and an expected value; no value tests that the path exists |

Headers and Query Parameters conditions test presence only: the header
or parameter has to be there, whatever its value. A condition on the
value itself (`equals` with a `value`) can be written through the API, an
MCP tool or an import, and the editor keeps it when you save the rule
again. The same channels accept `negate: true` on any condition, which
inverts it; the rules list prefixes such a condition with **NOT**. They
also accept condition types the editor does not offer: `url` (equals,
starts_with, contains, regex, wildcard, equals_without_query), `boolean`
(ssl, has_request_body, has_query_params), a list of methods, and the
path operator `matches`, which takes a wildcard or `^` regex like a host
pattern.

`has_request_body` is answered from the request's head, since a rule runs
before the body has arrived: a request has a body when it declares one,
with a `Content-Length` above zero or a chunked transfer coding on
HTTP/1.1, and on HTTP/2 when its HEADERS frame does not end the stream and
does not say `content-length: 0`. A chunked body, or an HTTP/2 one without
a declared length, counts even if it turns out to be empty. The same
holds for the condition on a mock or spy.

Conditions see the request as earlier rules left it, so a rule with
**Continue Processing** can feed a later one.

### Body conditions

The three body conditions work as they do on a
[mock or spy](tests.md#body-conditions), and like those they hold only
while the tenant's **Allow body matching** is on in
[**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings); while
it is off a rule with one never applies, and the editor says so under
the conditions.

A rule runs before the request body has arrived, so the proxy first
applies the rules to the request head. Only when a rule whose other
conditions hold has a body condition does it read the request body into
memory, up to the tenant's **Body matching cap**, and apply the rules
again with it; mocks and spies are then matched on the same body. That
request reaches the upstream only after the client has sent all of it.
Every other request streams as before. A body over the cap, or on HTTP/2
one without a `Content-Length` or in a content coding the proxy cannot
decode, is not read: the rule's body conditions do not hold for it.

A negated body condition (`negate: true` through the API) holds when the
body does not match. A rule whose only conditions are body conditions is
refused unless its host pattern names one host: one under `*` or a regex
host could match every request and have every body read.

## Actions

**Request transformations** change the request before it is forwarded:

| Transformation      | Fields                                                      |
|---------------------|-------------------------------------------------------------|
| Protocol Rewrite    | Target protocol HTTP or HTTPS                               |
| Host Rewrite        | **Target host**, e.g. `localhost:8089`; one per rule         |
| Header Manipulation | **Add Headers** and **Modify Headers** (JSON objects), **Remove Headers** (comma-separated) |
| Path Transformation | **New path** — the path is replaced by this literal value    |
| Query Parameters    | Add, modify and remove query parameters, like headers        |

What each one does exactly:

- **Protocol Rewrite** sets the scheme. The port is swapped only between
  the defaults, 80 for HTTP and 443 for HTTPS; any other port stays.
- **Host Rewrite** replaces the host and port and rewrites the value of
  the `Host` header, keeping the name's casing as the client sent it. The
  scheme is kept, with one exception: a target of `localhost`, a
  `*.internal` or a `*.local` name on port 443, or on a port above 8000
  that ends in 443 such as 8443, is dialled over HTTPS.
- **Header Manipulation** runs Add, then Remove, then Modify. Add sets
  the header under the exact name you type, so an existing header with
  different casing is left in place next to it. Modify only changes a
  header that is already there, found case-insensitively, and stores it
  under the name you typed. Remove is case-insensitive. Add and Modify
  values may use `${client_ip}`, `${request_id}`, `${timestamp}` (Unix
  seconds), `${method}` and `${path}`; these are the only placeholders
  rules support, and they are not the `{{VAR}}` syntax of
  [variables](variables-and-auth-profiles.md). A header name has to be a
  valid one — letters, digits and ``!#$%&'*+-.^_`|~``, no spaces and no
  colon — or the rule is refused with "is not a valid header name". A
  rule cannot change `Content-Length` or `Transfer-Encoding` of a
  request, in any casing: the body is forwarded as the client framed it,
  and such a change is ignored.
- **Path Transformation** replaces the whole path with the literal you
  type, adding the leading `/` if it is missing, and keeps the query
  string. The field's placeholder text shows `$1`, but there are no
  capture groups: the value is taken as written. It may not contain a
  space or a control character (write `%20` for a space); such a rule is
  refused with "carries a space or a control character".
- **Query Parameters** Add sets a parameter, Remove drops it, and Modify
  sets it whether or not it exists — unlike Modify for headers.
  Placeholders are not substituted in query values.

Through the API, an MCP tool or an import a rule can also carry
`rewrite_url` (a full `target_url`), a `path` transformation with action
`prefix`, `strip_prefix` or `rewrite`, and a header `set`, which replaces
a header case-insensitively.

A WebSocket handshake is a request too, and request transformations
apply to it before the upgrade: a rule can add a header to it or send it
to another host. On a [reverse site](reverse-proxy.md) the WebSocket
always goes to the site's upstream. Response transformations do not apply
to a WebSocket.

**Response transformations** offer Header Manipulation, applied to the
header list as it arrives so duplicate headers such as `Set-Cookie`
survive, and Body.

### Body transformations

A **Body** transformation, on the request or the response side, rewrites
the body:

| Action        | Fields | Effect |
|---------------|--------|--------|
| Replace       | Value  | The body becomes the value |
| Append, Prepend | Value | The value goes after, or before, the body |
| Regex replace | Pattern, replacement | Every match of the pattern is replaced |
| JSON set      | Field, value | Sets the field of a JSON object body. The field is a dot path, `user.address.city`, where a number addresses an array element (`items.0.price`); missing (or null) objects along it are created, and a string, number or boolean in the way makes the action skip rather than be replaced. The value is JSON: `42` is a number, `"42"` a string, and text that is not JSON is set as a string |
| JSON remove   | Field  | Removes the field |
| JSON merge    | Value (a JSON object) | Merges the object into the body, nested objects key by key |

Keys keep their order and only what the transformation names changes in
meaning, but a JSON action writes the whole body again: whitespace goes,
numbers are written in a canonical form (`1e3` becomes `1.0e3`, `1.50`
becomes `1.5`) and escaped characters are written out (`\u00e9` becomes
`é`). A key that appears twice in one object stays twice; JSON set
changes the first one and JSON remove removes both. A
JSON action on a body that is not a JSON object is skipped, and the other
actions of the rule still run. A rule with an action that could never
work (a pattern that does not compile, a JSON action without a field, a
merge value that is not an object) is refused when you save it.

Body transformations are applied only while the tenant's **Allow body
transformations** is on in
[**Proxy Settings**](app:/tenants/{tenant}?tenants_tab=settings), and they
are expensive: the request or response is held in memory, up to the
tenant's **Body inspection cap**, decoded, rewritten, compressed again
with its own coding and only then sent on with a new `Content-Length`,
so the upstream or the client gets nothing until the whole body has
arrived. A body over the cap, or one the rule would make larger than the
cap, one in a coding the proxy cannot decode, a request without a body, a 206 partial response, a HEAD, 204 or 304
response and a `text/event-stream` response go through untouched. The
rule's [execution](#executions) records under **Transformations Applied**
whether its body transformations were applied, left the body unchanged,
or were skipped and why.

Mocks and spies are matched, and the exchange is recorded, on the body as
the client or the upstream sent it, not as the rule left it. The exchange
keeps the body the rules produced as well: on the monitor's
[HTTP](app:/monitor?monitor_tab=http) tab an expanded exchange whose body
a rule rewrote has an **As sent** / **After rules** switch above that
body, and the rule's execution shows the two side by side. Both are
masked like any recorded body.

**Configuration Overrides** replace three tenant settings for the
requests a rule matches. They need the `rule_overrides` licence feature;
without it neither this section nor the rule list's override badges
are shown, and an override already saved on a rule is kept but never
applied. **Retry Policy** replaces the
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
must recompile before an override takes effect. The
[rule list](app:/routing-rules?rules_tab=rules) shows each override as a
badge, and the [Executions](app:/routing-rules?rules_tab=executions) tab
lists the overrides a rule contributed to each request.

## A rule as the engine sees it

In the default *interpreted* mode the engine keeps each tenant's enabled
rules in an in-memory cache and walks them in priority order for every
request whose host matches at least one host pattern. Saving, enabling,
disabling or deleting a rule clears the cache, so a change applies to the
next request without a restart.

Compiling rules and activating a version are gated by the
`compiled_rules` licensing feature; without it the compile controls are
not shown and a tenant runs on the interpreted matcher, which is the
default and needs no configuration. A version that was active when a licence lapsed
keeps serving, and the [compilation bar](#after-a-licence-lapse) stays
for as long as that version is active, reduced to switching back to
interpreted. The rest of this section describes
what compilation adds.

With compiled rules the same rules become one Elixir module per version.
Each rule is a function clause whose head carries what can be proved
before any code runs — an exact host, an explicit port, a path equality
or prefix, a single method, and header or query equality with a concrete
value — and the runtime turns those heads into a decision tree, so
matching costs about the same whether the first rule or the last one
fires. Everything else — wildcard and regex hosts, Contains and Regex
operators, client IP, protocol, a header or parameter presence check, a
negated condition — is checked in the clause body by the same code the
interpreted matcher runs, so both modes agree by construction. A
**Continue** cascade is compiled too: a matched rule's transformations are
applied and the remaining rules are matched against the transformed
request.

## Order and versions

Rules are sorted by **Priority**, lowest number first; rules with the
same priority run in name order. The first rule that matches applies its
transformations and, unless it has **Continue Processing** on, ends the
evaluation. With Continue on, the transformed request is matched against
the remaining rules, and every rule that fired is listed on the exchange.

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

### Restoring an earlier version of a rule

Every save records a version of the rule, and so does clicking the
Enabled/Disabled toggle in the [list](app:/routing-rules?rules_tab=rules).
With the `version_history` feature
licensed, the editor shows a **History** button for an existing rule. The
**Rule History** panel lists one row per version with its action, the
number of fields it changed and its time; expanding a row shows those
fields. **Restore this version** re-applies only the fields that version
changed and records the restore as a new version. Tick two rows to
**Compare Selected**; **Load more...** fetches twenty more. Compiled rule
sets are versioned separately — see below.

## The rules list

The [**Rules**](app:/routing-rules?rules_tab=rules) tab of the
[Routing Rules page](app:/routing-rules) lists the tenant's rules.
[**New Rule**](app:/routing-rules/new) opens the editor, **Export**
downloads a ZIP with one YAML file per rule and **Import** leads to the
[import page](import-export.md#importing). The filter panel, which
collapses to a bar showing how many filters are active, narrows the list
by **Name/Description** (a substring of either), **Pattern** (a substring
of the host pattern), **Status** and **Continue**. **Clear** resets those
four; label chips have their own **Clear all**.

### Grouping and filtering the list

**Tree** is the default view. It groups rules by a key you pick: the
synthetic keys `host` (the host pattern, the default) and `name`, plus
every label key your rules carry. **+ Add level** nests another key
below; rules without the key gather under **(no key)**. **Collapse all**
folds the tree, and Alt-clicking a chevron folds or opens a whole branch.
Each group has **Enable all**, **Disable all** and **Delete all** buttons;
the delete asks for confirmation, and a toast reports the outcome. A leaf
shows the priority as `P100`, a green or grey status dot, the host
pattern, a **Continue** badge when set, and inline buttons: pause or play
to toggle it, a beaker to open the [rule tester](#the-rule-tester), a
pencil to edit and a bin to delete. The tree always shows every
matching rule.

Clicking a label in a rule's expanded details, in either view, adds a
`key: value` chip under **Labels:** that narrows the list to rules
carrying it; each further label narrows it more. × on a chip removes that
one and **Clear all** removes them all.

**Table** shows twenty rules per page with **Name / Description** (and a
badge per configuration override), **Pattern**, **Priority**, **Status**
— **Enabled** or **Disabled**, click to toggle — and **Continue**
(**Continue** or **Terminal**). Every column header sorts; the default
order is priority ascending. Expanding a row shows the rule's **ID** with
a copy button, its description, a **Settings:** line with priority,
Continue or Terminal and Enabled or Disabled, its labels and override
badges, **Match Conditions** (the host pattern first, then one line per
condition, `NOT` in front of a negated one), the request and response
transformations, and its created and updated times in UTC. A header or
parameter whose name looks like a credential — it contains `auth`,
`token`, `secret`, `passw`, `api-key`/`api_key` or `cookie` — is shown as
`•••` here. The expanded row also has the **Actions** menu:
**Enable**/**Disable**, **Test Rule**, **Edit**, **Delete**. Deleting a
rule also deletes its rows on the
[Executions](app:/routing-rules?rules_tab=executions) tab.

### Enabling, disabling and deleting rules

One rule: the pause or play button on a tree leaf, a click on the
**Status** badge in the table, or **Enable**/**Disable** and **Delete**
in the expanded row's **Actions** menu. Many rules: **Enable all**,
**Disable all** and **Delete all** on a tree group, the last after a
confirmation. Creating, changing and deleting rules needs the
`tenant_admin` role, in the application, over the JSON:API and through
the MCP tools. Other members read: they see the list and the
executions, **Test Rule** and **Export** work, the row's action is
**View** and opens the rule with every field disabled, and **New Rule**,
**Import** and the enable, disable and delete controls are not shown. Deleting a rule
deletes its executions with it.

The view, grouping, expanded rows, filters, label chips, sort order and
table page are kept in the URL, so a bookmarked or shared link opens the
list the same way; a page past the end opens the last one. A disabled rule
is skipped by the interpreted engine at once; a compiled version keeps
it until recompiled.

## The rule tester

**Test Rule** opens a modal with a request to run through the engine:
**Protocol** (HTTP or HTTPS), **Method** (GET, POST, PUT, PATCH or
DELETE), **Host** (pre-filled with the host pattern), **Path** (the
rule's first path condition, or `/test`), **Query Parameters** and
**Headers**, one `Name: value` per line, pre-filled with the Host header.
The client address is always `127.0.0.1`. The run uses every enabled rule
of the tenant in the tenant's current mode, so an active compiled version
answers for its compiled rules, not for an edit you have not recompiled.
Nothing is sent upstream.

The result shows the original request, the transformed request and
**Transformations Applied**: the URL change, if any, and the names of
headers added or removed. **✓ Rule matched and applied** means the
engine applied this rule to the request — its host pattern and
conditions held — whether or not it changed anything; **⚠ Rule did not
match** means it was not among the rules applied.

## The rule editor

### Creating a rule

[**New Rule**](app:/routing-rules/new) and **Edit** open the editor at
`/routing-rules/new` and `/routing-rules/<id>/edit`. On the left:
**Name** (unique within the
tenant, up to 255 characters), **Description (Optional)** (up to 1000),
**Host Pattern** (up to 255), **Priority (lower = higher priority)** from
1 to 1000 (default 100), **Enabled**, **Continue Processing**, **Labels**
(key, value, **Add**; a blank key is ignored, the bin removes a label) and
**Match Conditions**, added from **Add condition...**. On the right:
**Configuration Overrides (Optional)** (only with `rule_overrides`
licensed), **Request Transformations** and **Response Transformations**,
each added from a drop-down. Header and query manipulations take JSON
such as `{"X-Env": "staging"}` for add and modify and a comma-separated
list for remove; a value that is not a JSON
object is stored as an empty one, without a warning, so check the
expanded row in the [list](app:/routing-rules?rules_tab=rules) after
saving. Picking **Host Rewrite** a second time is refused at once with
"Only one host rewrite is allowed per rule".

**Create Rule** or **Update Rule** validates the rule — a duplicate name,
a condition without a type — and shows a problem above the form without
saving. A successful save clears
the tenant's rule cache.

## Executions

The [**Executions**](app:/routing-rules?rules_tab=executions) tab lists
one row per rule that fired on a request. In interpreted mode every
firing is recorded, written in the background
after the request has gone on; a compiled version records them only when
compiled with **Record rule execution**.

### Checking that a rule fired

Find the request on the monitor's
[HTTP](app:/monitor?monitor_tab=http) tab: its **Rules** badge says
whether rules acted on it and opens its rows here, already filtered by
**Exchange ID**. No row for a request you expected to match means the
host pattern or a condition did not hold, the rule is disabled, or — on
a compiled tenant — the active version predates the rule or was
compiled without **Record rule execution**.

| Column      | Meaning                                                      |
|-------------|--------------------------------------------------------------|
| Timestamp, Rule, Host, Method, Path | From the original request            |
| Status      | **Success**, or **Failed** with the error in the tooltip     |
| Mode        | Interpreted, or compiled with the version number             |
| Engine time | The whole evaluation's time, repeated on every row of a cascade |

Filters: **Rule Name** (a substring of the rule's current name), **Host**
and **Path** (both a substring of the full original URL), **Exchange ID**
(exact), **Status** (All, Success, Error) and **Time Range**, from
**Last 5 minutes** to **Last 7 days** plus **Custom Range**; the default
is **Last 1 hour**. In the three text filters a `|` separates
alternatives. Rows arrive live, twenty per page; **Pause** freezes the
window and counts what arrives as **N pending**, **Resume** reloads. A
banner offers **Go to Page 1** when new rows land while you are on a
later page. The filters, time range, expanded rows and page are kept in
the URL; a page past the end opens the last one, and a filter change
returns to page 1. With text filters set, the scan is capped to the most recent
rows and a notice names the cap and points to [Search](app:/search) for
older history; a query that takes longer than five seconds is abandoned
with a message.

An expanded row shows the **Original URL** and **Transformed URL**,
**Transformations Applied** (collapsible), the match **Status**
(**Conditions Matched** or **No Match**), **Result**, when it ran, the
method, the **Evaluation Mode** badge, **Total Rule Engine Time** against
**Rule Evaluation Time**, the execution, exchange and request IDs with
copy buttons, the rule's priority, name and description, and any
**Execution Error**. For a rule with body transformations, **Transformations
Applied** lists per side whether they were **applied**, left the body
**unchanged** or were **skipped** (with the reason), and any action that
was skipped; **Show before and after** then reads the exchange and shows
its body as sent beside the body after the rules, masked as on the
monitor. An exchange that retention has removed is reported as no longer
stored. **View Exchange** opens the exchange in
[search](search.md#simple-search) and **Edit Rule** opens the editor. A
rule that has since been deleted shows as `Rule 1234abcd...`. The same
details open from the monitor's [HTTP](app:/monitor?monitor_tab=http) tab
and from Search.

## Compilation status [pro]

With the `compiled_rules` feature licensed, a tenant admin or super
admin sees a compilation bar above the
[list](app:/routing-rules?rules_tab=rules); other members do not see it
at all. **Compile Rules** is disabled while a compile is running or while
the tenant has no enabled rule. It opens **Compilation Options**:
**Version Name** (optional), **Record rule execution** (on by default;
write Executions rows), **Record HTTP exchanges** (on by default; shown
as the **Recording** badge, while the streaming forwarders record
according to the tenant's recording settings regardless) and **Enable
debug mode** (off by default; it adds two log lines and nothing else).

### Compiling a version

Compiling takes the tenant's enabled rules and stores a new version with
its bytecode and source. Nothing changes for live traffic yet: a fresh
version is inert until it is activated, so compiling is always safe to do
on a running tenant. A compile is given sixty seconds, and one tenant
compiles one version at a time ("Compilation already in progress").

### Selecting a version

The version picker lists the newest versions up to the tenant's
`compiled_versions_to_keep` (200 by default), always including the active
one, plus **None (Use Interpreted)**, which returns the tenant to the
interpreted matcher. Selecting one does not switch to it — **Activate**
does. **Source** downloads the generated Elixir for the selected version
as `routing_rules_<tenant>_v<N>.ex`, and the bin deletes it; deleting the
active version switches the tenant to interpreted first. The cleanup
worker prunes versions beyond the retention count but never the active
one or one pinned to a proxy user. Activating is how you roll back too:
pick the previous version and activate it.

### After a licence lapse

Nothing on the proxy path checks the licence, so a version that was
active keeps serving. While a version is active the bar stays, with a
notice in place of **Compile Rules**, **Source** and the bin:
**Activate** appears only with **None (Use Interpreted)** selected. Once
None is active the bar is gone; stored versions are kept for when the
licence comes back. Activating or deleting a version is refused with "Compiled rules are not covered by the current
licence. Only None (Use Interpreted) can be activated." The MCP tools
follow the same rule: `deactivate_rules` and `set_active_rule_version`
with a null version stay open, `compile_rules` and a version number do
not.

Badges describe the selected version: **Active**, **Metrics** (rule
executions recorded), **Recording**, **Debug** or **No Recording**. Two
warnings show whichever version is selected: **Last compile failed**
(hover for the error; the **Last compiled** time keeps showing the last
success) and **Rules changed**, meaning a rule was saved or deleted after
the active version was compiled — that version keeps serving the old rules
until you recompile. Without an active version the badge does not appear:
interpreted matching uses every rule as soon as it is saved, so there is
nothing to recompile. The badge appears as soon as a rule changes, including
a change made in another browser tab, over the API or through an import,
without reloading the page. On a multi-instance installation another node picks up
an activation within five minutes, through its own cache, rather than at
once.

Which version a given client gets can also be pinned per proxy user — see
[Pinning a version to one proxy user](members-and-proxy-users.md#pinning-a-version-to-one-proxy-user).
