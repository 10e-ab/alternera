---
title: API definitions
section: Traffic control
order: 13
summary: Keep an OpenAPI definition of each API the proxy serves, and see where it and the pipelines disagree.
verified: "0.9.0"
---

An API definition is an OpenAPI 3.1 document for an API the tenant runs
through the proxy, with the hosts it covers, and the
[stored schemas](pipeline-schemas.md) under its namespace (see
[Schemas](#schemas)). The pipelines decide what the
proxy does; the definition says what the API should look like. Neither
changes the other: a drift report lists, per operation, which pipelines
handle it and where the two disagree. The tenant's definitions are on the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab of the Pipelines page.

## The APIs tab

The tab lists the tenant's definitions by name, in a table like the
[**Tests**](app:/tests) one. Under the name are the definition's
namespace and description, a line of counts (its operations, its
[examples](#examples) and the schemas it holds: the stored schemas
under its namespace and any its document writes under
`components.schemas`) and its labels.
**Hosts** is a reverse site's name, or the hosts the definition lists,
with its base path; **schemas only** for a definition with no operations
and no hosts. **Drift** says whether the definition and the pipelines
under its hosts agree: **In step**, or **Drift in 2 of 4** when two of
its four operations differ (see [Drift](#drift)); a library has none.
**Version** is the newest [release](#releases) and the revision, or the
revision alone before a release, with the definition's
[Draft, Active and Live](#draft-active-and-live) versions under it. Drift and Version are filled in a
moment after the list shows, and Drift follows a pipeline or a schema
saved while the tab is open. On a narrow window the hosts move under the
name and Version is left out; **Updated**, when the definition was last
saved, shows on a wide one. A click on **Name** or **Updated** sorts by
it.

The sidebar has quick filters: **All APIs**, **Drifting** (at least one
operation drifts) and **Unreleased changes** (the draft differs from
the active version), each with how many definitions it leaves once the
column it reads is filled in. The one in use is kept in the address.

A click on a row opens the definition to read, in place, without opening
its editor. The opened row is the same for everyone who may see the
definition. From the top it shows:

- the namespace, the libraries the document depends on and who made the
  newest release and when;
- one line for each operation: its method, path and summary, and whether
  it is **In step**, drifts (with how many facts differ) or is **Not
  implemented** by any pipeline. **Docs** beside them opens the
  definition's [docs](#the-docs-page);
- any examples of operations the document no longer has;
- the schemas the definition holds: each stored schema opens in the
  Workbench, and a schema written in the document's `components.schemas`
  is listed by name.

A click on an operation's line opens it:

- its summary and description;
- **Open in the docs** at that operation;
- the pipelines its request goes through (the last one answers it), each
  a link to its flow;
- its examples;
- the facts that differ between the definition and the pipelines.

An example shows the request it makes beside the responses it expects,
and whether it is still valid against the document. An operation with
several examples names them in a row of buttons, or in a list to pick
from when there are more than four, in the order set on the definition's
[Examples](#examples) tab, and shows the first until you pick another.
**Open** opens the example to edit it and **Try**
sends it, as in the editor's [Examples](#examples) tab.

To change a definition, use **Edit** in the opened row or the pencil at
the row's end: both open it in the Workbench. **Delete** is in the
opened row too, and so is **History** where licensing covers version
history. Below the list, **Schemas not in a
definition** lists any schema saved without a namespace before every
schema needed one. Tenant admins and developers add a definition in one
of five ways:

- **New** → **API** makes a definition with an empty document, titled
  with its name, for you to write in.
- **New** → **Schema library** makes a definition for schemas several
  APIs share (`common`, say): it asks only for a name, a namespace and a
  description, has no hosts, and opens on its **Schemas** tab, where
  **New schema** adds the first one. The dialog's **API** / **Schema
  library** switch changes between the two.
- **Import** reads an OpenAPI file, 3.0 or 3.1, JSON or YAML, of at
  most 4 MiB. A 3.0 file
  is converted to 3.1. The schemas under `components.schemas` become
  [stored schemas](pipeline-schemas.md) under the definition's namespace,
  and the document refers to them by name. The file is kept as you wrote
  it, comments and key order included: each schema keeps its own lines
  of the file, and the document the rest. A JSON file is turned into
  YAML. What the import did shows above the list: the schemas it
  created, updated and left unchanged, and any part it could not cut
  from the file as it was (an anchor shared between two schemas, a
  schema written on one line in braces, a 3.0 schema it converted),
  which it wrote out fresh, without its comments.
  The file's named examples (`examples` under a parameter, a request
  body, a response or a header) are kept apart from the document, one
  example for each key an operation's examples share: the key `found` on
  the `id` parameter and on the 200 response is one scenario, a request
  and the answer it gets. The import counts the examples it created,
  updated and left unchanged, and names an example it could not keep
  whole (one key on two request body media types keeps the JSON one).
- **Generate** writes a document from the pipelines under the hosts you
  pick: an operation for every enabled pipeline, not private, with a method condition
  and a path template or an exact path (the **equals** operator), with its path parameters and the request and
  response bodies its **Validate JSON** steps check. **Title** is the
  document's title, the name when you leave it blank. The pipelines it
  left out are listed above the table, each with the reason.
- **From traffic** writes a document from the requests the proxy
  recorded to the hosts you pick in the last 7 days (the newest 2,000),
  read within what you may see unmasked. It needs the Workbench, and
  says so when nothing was recorded.

  What it reads:

  - A request a [Serve API definition](plugin-serve_api.md) step
    answered is a document, not a call to the API, and is left out, here
    and in **Check traffic**; what another step of the same pipeline
    answered is read.
  - A body the proxy recorded only in part, or one larger than the
    tenant's body inspection limit, is left out (as are the older bodies
    once 64 MiB of them have been read), and the schema it belonged to
    says how many were.

  What it writes:

  - An operation for each method and path. What looks like an id (a
    number, a UUID, a long hex or token string), or a place with ten or
    more different values under one collection (`/users/alice`,
    `/users/bob`, ...), becomes a parameter named after the segment
    before it (`/orders/123` becomes `/orders/{orderId}`).
  - For each operation, the query names seen, a response per status seen
    and, for JSON bodies, a schema of their types and members, merged
    over every request, with a member every body had marked required.
  - A schema never holds a value: no `enum`, `const`, example, default,
    `pattern` or `format`.

  The definition is created empty and its Workbench tab opens with the
  inferred document as an unsaved change, on the **Document** tab with a
  note of what was inferred: read it and correct it, then **Save** writes
  it as a re-import does, its schemas into the namespace; **Discard**
  leaves the definition empty.

Each asks for the same settings: a **Name**, a **Namespace** (where the
definition's schemas live: `Order` under `orders` is the schema
`orders/Order`; no two definitions share one), a **Description** and the
**Hosts**. Until you change it, the namespace follows the name: "Orders
API" suggests `orders`. A definition whose document has no operations,
only schemas, needs no hosts; the list marks it **Library**. Under **Hosts**, **Reverse site** follows a
[reverse site](reverse-proxy.md#sites)'s hostnames as they change, and
**Hosts** lists them, one per line, each an exact host or `*.suffix` for
every name below the suffix.

**Base path** limits the API to the paths under it on those hosts, as
the path of an OpenAPI `servers` URL does: under `/shop/v1`, the
document's path `/orders` is the request path `/shop/v1/orders`. Write
the document's paths after the base path, not with it: a document whose
paths already start with `/shop/v1` would be read as `/shop/v1/shop/v1/…`.
Leave it blank when the document's paths are the request paths. An
import fills it from the file's `servers` when every server's URL has
the same path (a `{variable}` in the host is fine, one in the path is
not), and so does a re-import into a definition that has none; **Generate** keeps only the pipelines whose path
templates or exact paths are under it, and writes their paths without it.

A new definition opens in a Workbench tab of its
own, and every row has **Edit**, which opens it there, and, where
licensing covers version history, **History**.
**Delete** asks first and deletes the definition's schemas with it,
unless something outside the definition uses one (see
[Schemas](#schemas)); a revision that a release pinned stays readable for
that release. A
definition that a [**Validate API definition**](plugin-validate_api.md)
step names cannot be deleted or renamed: the refusal names the pipelines
and steps, so change or remove those first. The same goes for a
[**Serve API definition**](plugin-serve_api.md) step, and for one a
[**Serve API docs**](plugin-api_docs.md) step lists by name. Everyone
else sees the list without the buttons that write.

## Schemas

A definition holds the [stored schemas](pipeline-schemas.md) directly
under its namespace: the definition with the namespace `orders` holds
`orders/Order` and `orders/Line`, but not `orders/v2/Line`, which belongs
to the namespace `orders/v2`. Its document refers to them as
`registry:orders/Order`, and so does any Validate JSON step, in any
pipeline.

A definition does not need operations. One whose document has no paths,
only schemas, is a library of shapes several APIs share: the definition
`common`, say, holding `common/HealthResponse` and `common/Error`. It
needs no hosts and has no drift.

A new schema needs a namespace (`orders/Order`, not `Order`). Saving one
in a namespace no definition has creates a definition that only holds
schemas, named after the namespace (or `<namespace> schemas` when a
definition already has that name). Schemas are often written before the
API: when you later create an API (with hosts or operations) in a
namespace a schema library holds, the library becomes that API. It keeps
its history, a description you gave it and its schemas; only a second
library, or an API's namespace, is refused. A namespace cannot change
while schemas are under it. Deleting a definition deletes its schemas
with it; it is refused while one of them is used outside the definition
(by a pipeline, another definition or a schema in another namespace), and
the refusal names the schema and what uses it.

The definition's **Schemas** tab lists them by their short name (`Order`
for `orders/Order`), with what uses each, and **New schema** adds one
under the namespace; see [Pipeline schemas](pipeline-schemas.md#where-schemas-are)
for the schema editor.

## Examples

An example is a scenario of one operation: a use case, the request it
sends and the responses it expects, under a name such as `open-orders`.
The definition keeps its examples apart from the document, one per
operation and name: an import reads the file's named examples into them
(see [The APIs tab](#the-apis-tab)), and **Download** and a
[Serve API definition](plugin-serve_api.md) step write them back into the
document as named examples under their name.

The definition's **Examples** tab lists them, the ones out of date
first, with the operation, the name, the response statuses, and in words
whether it is valid against its operation's schemas: **Valid**,
**Invalid** with how many values the schemas refuse (the paths in the
pill's tooltip), or **Out of date**. A wide window adds the summary and
the revision; on a narrow one the summary is in the name's tooltip. A
count of the parts **Try** has to leave for you to
fill in follows. A click on the name opens the example in the Workbench;
tenant admins and developers pick an operation and press **New
example**, or **Delete** an example. The [**APIs**](app:/pipelines?pipelines_tab=apis) tab counts
each definition's examples.

An operation's examples are listed in an order you set: for tenant
admins and developers, each row of an operation with more than one
example has an up and a down arrow, here and in the operation's rows on the **Drift** tab,
and a press moves the example at once. A new example lands last, however
it was made. The order is the one the APIs tab shows an operation's
examples in, the first being the one it opens on, the one an export and
a new release list them in, and the one **Download** and a Serve API
definition step write an operation's named examples in, in YAML and in
JSON. An imported file's examples come in by name, not in the file's
order. Moving an example takes no new revision.

**Generate examples**, for tenant admins and developers, makes an
example from the schemas for every operation that has none, under the name `generated`. It
first lists the operations it will make one for and how many already
have examples, which it leaves alone; **Generate** makes them, and an
operation it could not make one for is named above the list. Rename or
rewrite them as you would any example.

The example's tab shows its operation, a link to the definition, the
name, and the saved summary and description, then the scenario as YAML.
For tenant admins and developers the name is a field: type another and
**Save** renames the example, which takes a new revision as a change to its text does. A
name another example of the same operation has is refused. A release
made before the rename keeps the name the example had then, and a file
or export that still has the old name brings it back as a second example
when imported:

```yaml
summary: A customer's open orders
request:
  query:
    status: open
  headers:
    Accept-Language: en
responses:
  - status: "200"
    mediaType: application/json
    value: [{ id: ord_1042, status: open }]
```

`request` takes `path`, `query`, `headers`, `cookies` and a `body` with
its `mediaType` and a `value`; `responses` is a list, each with a
`status`, a `mediaType`, a `value` and `headers`. A new example starts
from its operation's schemas: every path parameter and each required one,
the request body (JSON first) and the first success status with its body
and required headers. Each value is the schema's own example, default or
first allowed value where it gives one, else one made from the type and
its limits (a `date` format gets a date, a `minimum` is kept). A
`pattern` is not followed, so such a value shows as a misfit to correct.
When the definition does not compile, the parameters start empty
instead; an empty path value is one **Try** leaves for you to fill in.
A name you type, for a new example or a rename, is
letters, digits, dots, dashes and underscores; a name an imported
document gave is kept as it is until you change it. A save is refused when the
example names a parameter, status or media type its operation does not
have. A value that does not fit its schema is a warning under the text,
never a refusal. The checks follow a save of the definition or of a
schema at once, also one made in another tab.

When the document changes under an example (a path renamed, a parameter
dropped), the example is kept and marked **Out of date**, with what the
definition no longer has. **Download** and Serve API leave it out until
it fits again.

**Try**, on the example's tab, on a row of the Examples tab and on the
Drift tab, opens a [Send request](replay.md#trying-an-example) tab with
the example's request filled in.

The [assistant](assistant.md) can list, read, write and delete examples
too, make an example's text from the schemas as a new example starts,
and reads an operation's example names with its definition.

### Save as example

**Save as example** turns a real request into an example. It is in the
**Actions** menu of an exchange in the [**HTTP**](app:/monitor?monitor_tab=http)
monitor and in Search, for those who may write pipelines, and beside the
response of a [Send request](replay.md#the-result) tab once it has
sent. The request's host picks the definition (one of its hosts, a
`*.` host matching any name under it; with several, the first by name
with an operation for the request), and its method and path less the
base path pick the operation. A request no definition covers, or that is
no operation of one, is refused with the reason.

A new example's tab of that operation opens, unsaved, with the scenario
filled in: the path, query and header parameters the operation declares,
the request body, and the response's status (as the definition lists it,
so a `409` under a `4XX` response is written `4XX`), media type, body and
the response headers the operation declares. Each parameter and header
value is read from the text the request sent as its schema and style
say, as a [**Validate API definition**](plugin-validate_api.md) step reads it: an
`integer` path id `2` is the number `2`, a `boolean` query `true` is
`true`, a list is split on its style's separator, and an object is
gathered from its `deepObject` pairs (`filter[size]=3`) or its `form` or
`simple` text (`page=n,2,per,10`). Text that does not read as its type
stays text, so the example shows it as a misfit. A box above the text
lists what was left out:

- `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie` and the
  tenant's masked headers, which are never taken;
- a query parameter the operation does not declare;
- a value the tenant's masking hides, left out by its place in the body
  rather than written as a stand-in, since Serve API may publish the
  example; the tenant's masking applies even for a viewer who sees the
  values;
- a body that is not text, or JSON that does not parse;
- a body whose media type the operation does not list for the request,
  or for the response's status.

Path parameters are taken as the request wrote them: the tenant's
masking covers headers, the query and bodies, not the URL path, so check
a path that carries a token or an id you would not publish before you
save.

A body the recording cut short is not taken. The summary names the
request it came from; rewrite it and pick a name before **Save**. An open
tab with unsaved text is not overwritten.

### From traffic

**From traffic**, on the **Examples** tab for tenant admins and
developers, makes examples from many recorded requests at once: one for each operation
and response status the traffic shows, named `traffic-` and the status
(`traffic-200`, `traffic-404`). It reads the requests the
[**Drift**](#recorded-traffic) tab's traffic check reads, over the time range that
tab shows (the last 7 days unless you picked another), the newest 2,000,
and takes each one as **Save as example** would, with the same masking
and the same things left out.

It first shows a plan: how many requests it read and how many were under
no operation, then each example it will make with the request it chose
(a link that opens it), whether that request fits the operation's
schemas, and what it leaves out. For each operation and status it reads
the newest three requests the recording kept whole and chooses, in
order, one that fits and leaves nothing out, one that fits, or the
newest. A status that already has its `traffic-` example is left alone,
so a second run adds only the statuses that are new, and an operation's
other examples are kept. The plan also names what it cannot make, with
the reason: no request recorded whole (a body cut by the recording, or
larger than the tenant inspects), or a status the definition does not
list. It makes at most 50 examples at once and says how many are left for
a next run.

**Make** saves them, each through the same checks as any example; one
refused is named above the list and the rest are still made. Rename or
rewrite them as you would any other example.

## Drift

The **Drift** tab of a definition compares it with the pipelines under its
hosts. Each operation is tried as a request to the definition's first
host: its method, and the base path followed by its path, with every
parameter filled in. The
pipelines that match that request, in the order they run, are the
operation's **Pipelines**; the last is the one whose Implementation
answers. Press a pipeline's name to open its flow.

Each operation is one line: its method, its path, and how it is handled
and whether it drifts, in words and in colour. Every operation starts
closed; press a line to open or close it. The
**All**, **Drift** and **Not implemented** buttons above the list keep
the operations of that kind, each with its count.

How it is handled:

- **One-to-one**: a pipeline matches this operation and nothing else (its
  one method, a path template of the same shape or that exact path, and no
  other condition).
- **Covered**: the pipeline that answers matches more than this
  operation; the reasons are listed under it.
- **Not implemented**: no pipeline answers it. Tenant admins and
  developers get **Create pipeline**, which opens a new pipeline for the operation: the
  definition's first host, the operation's method and its path, after the
  base path, as a template, named after its `operationId`. Nothing is saved until you
  press **Create**, which is offered at once.

For an operation a pipeline answers, the facts the two state are compared:
the path parameters, the request body's schema, the responses' schemas,
the name against the `operationId`, the summary against the pipeline's
description, and the scopes. Each is **Same**, **Differs**, **Only in the
definition** or **Only in the pipeline**, and an operation where any
differs, or that nothing implements, is marked **Drift**; otherwise **In
step**. An open operation shows the facts that differ; **Show the N
facts that agree** adds the rest, each with its value once. A long value is cut
to one line: press it to see it whole. A body counts on the pipeline's side only when a **Validate JSON**
step checks it and fails on a mismatch, before any step that changes the
body; the note beside it says when one is there but does not count, and
why. The bodies are read across all the operation's **Pipelines**, not
only the one that answers: the check nearest the client counts, so a
shared pipeline wrapped around the endpoint can check the response that
an inner one builds (its name is in the note). A check does not count
when a pipeline between it and the client has a step on that side that
writes the body (a Respond on the response side, or a Transform, Set,
Script or Map that writes it rather than a header or a variable). A [**Validate API definition**](plugin-validate_api.md) step placed
the same way checks the body against a definition instead: against this
one, the request body and responses count as **Same**, whatever either
states; against another, as **Differs**, with a note naming it.

Two more facts look at what the operation's **Pipelines** do themselves,
not at the checks. Both go one way only: what the pipelines can do and the
definition does not state is drift, while what the definition states and
no step does is not, since the upstream may do it. The note under each
fact has one line per finding and names the pipeline and step it comes
from.

- **Answers**: the statuses the pipelines' own **Respond** steps answer
  with, anywhere in the flow or On error, and the status of each **Fail**
  step that gives one, against the definition's responses. A status
  counts as listed when the definition gives it, or its range, such as
  `4XX`; `default` covers nothing. A status not listed is **Only in the
  pipeline**. For a listed status, a Respond step **Differs** when its
  content type is not one the response lists, when it sends a body where
  the response has no content or none where it has some, or when its
  body is JSON written out in full that does not match the response's
  schema. A status or body built from a template, such as
  `${error.status}`, cannot be known before the request: the note says so
  and it is not compared. What the upstream answers is not read. A Fail
  counts only when its status can reach the client: not when it is set
  to go on, when a catch keeps its error, or when the On error it reaches
  always answers with a status of its own (the catch's and On error's
  own Respond steps are read instead).
- **Parameters**: the query parameters and request headers the pipelines
  read, in their match conditions, the conditions inside the flow, the
  locations a step reads from, and a cache key's `${header.<name>}`,
  against the parameters the operation declares, an API key from its
  security schemes included. A parameter read but not declared is **Only
  in the pipeline**. Headers that are not described as parameters, such
  as `Authorization`, `Accept`, `Content-Type`, `Host` and the
  `X-Forwarded-*` ones, are not compared. Where a step may read more than
  can be named, such as a Script or a step reading every query
  parameter, the note says so.

Last, folded with their count, come the **Pipelines the definition does
not describe**: pipelines that answer requests to the definition's hosts
(and under its base path)
but that no operation in the document reaches. That is an endpoint the
document leaves out, or a pipeline that matches any host or a pattern
wider than the API (a health check, a catch-all "not found"). Press a
name to open it.

Tenant admins and developers get **Add to the definition** beside a
pipeline whose operations the document can take. A pipeline that cannot be added says
why instead: it has no path template, exact path or method condition, or
the document already has all its operations.

What it writes: an operation for each method of the pipeline's method
condition that the document lacks, at its path template after the base
path. A path the document already writes with other parameter names,
`/orders/{orderId}` for `/orders/{id}`, is the same path, and the
operation goes under it with the document's names. Each operation is
written as **Generate** writes one, from that pipeline's name,
description, path parameters and **Validate JSON** steps.

What traffic fills in: it also reads the requests recorded to the hosts
in the last 7 days (within what you may see unmasked) and fills, from
the ones that pipeline's methods and path match, what the pipeline does
not state:

- the statuses answered (in place of the bare default response a
  pipeline without a response check gives, or beside the ones it lists);
- the content types of their bodies and of the request body;
- the query names seen.

What the pipeline states always wins. It writes no body schema from the
traffic: a schema the pipeline's **Validate JSON** does not check would
show as drift as soon as you save.

Until you save: the operations go into the document, which opens with a
note of what was added; nothing is saved until you press **Save**, and
the rest of the document stays as you wrote it. The report reads the
saved definition, so until you save, a pipeline or traffic group you
added stays in its list marked **Added, not saved** instead of offering
**Add** again; **Discard** offers it again.

An operation with examples carries an **N examples** pill on its line,
and its details list them, each with **Try** (see
[Examples](#examples)).

The Drift tab's report is read when the tab opens, after a save, when the definition
is saved elsewhere, and shortly after any pipeline in the tenant is saved
or deleted, by you, someone else or the assistant; **Refresh** reads it
again at any time. While **Fix drifts** is open the report stays as it
was when you opened it. With
[release control](pipelines.md#releases) on, **Candidates** compares the
saved definition with the saved pipelines, and **Live** the definition and
the pipelines of the active release.

### Recorded traffic

Under the list, **Check traffic** compares the requests the proxy
recorded to the definition's hosts in the time range beside it (the
last 7 days at first; the same picker as the monitor's, with its ‹ › and
**Custom** dates; the newest 2,000) with the document on the side shown
(the saved one, or under **Live** the released one). It reads them only
when you press it, and **Check again** reads them anew; a new time range
reads them again for a check on show. **Add with its pipeline** and
**Add** below read the same time range. Each request, its path after the base path (one outside
it is counted and left out), is matched to an operation as a
[**Validate API definition**](plugin-validate_api.md) step would match
it. Per operation seen, a table gives:

- how many requests reached it, and **Drift** or **In step**;
- **Statuses not listed**: statuses answered that its responses do not
  give (exactly, by range such as `4XX`, or under `default`), with how
  often and the times of the newest five, each opening that exchange,
  then how many more there are;
- **Request bodies** and **Response bodies**: how many JSON bodies were
  checked against the schema the operation gives, how many it refused,
  and for each of the newest ten refused, its time (opening that
  exchange) and where it failed and what the schema asked. It never
  shows a value. A body recorded only in part, larger than the body
  inspection limit, past the first 64 MiB of bodies the check reads,
  unreadable or not JSON is
  counted as not checked, and a value masked in the recording is not
  held against the schema;
- **Query names not declared**: query names seen that the operation does
  not list, for information; they do not count as drift.

Below the table come the requests no operation matches, with how many.
Those a pipeline from **Pipelines the definition does not describe**
answers are grouped under its path and named with it, and **Add with its
pipeline** adds it as **Add to the definition** above does. The rest
are grouped by method and a path with its ids written as parameters
(`GET /carts/{cartId}`), marked **no pipeline**, and their **Add to the
definition** adds an operation inferred from those requests alone, as
**From traffic** writes one, into the document, unsaved. Then come the
operations no recorded request reached. Headers
are not compared. Bodies and query names are read within what you may
see unmasked.

A row with drift has **Ask the assistant**, where the
[assistant](assistant.md) is available: it puts what the check found,
with the ids of those exchanges, in the assistant's message box, so the
assistant can read them and propose a fix. A message sent after you open
one of the exchange links also tells the assistant which exchange you
were looking at.

A pipeline with a [**Serve API definition**](plugin-serve_api.md) step
naming this definition is not listed among the pipelines the definition
does not describe: it serves the document.

### Fixing drift

Tenant admins and developers get **Fix drifts** above the list when
facts can be fixed, with how many. It walks through the drifting operations one at a time
and, for each fact that differs, asks how to fix it: change the
definition, change the pipeline, or leave it. Each answer says what it
would do, and the suggested one, marked **suggested**, is already
picked. A fact the wizard cannot fix says **Not fixed here** and why; a
fix that does only part of the job lists the rest under **Not done by
this fix**, there and again in the review, for you to do by hand after
applying it (adding a response's content type writes it without a
schema, for example). Where the [assistant](assistant.md) is available,
both have **Ask the assistant**, which puts a question about that fact,
naming the definition, the operation and the pipeline, in the assistant's
message box for you to send; the assistant then makes its change with
its own review and save, apart from **Apply**. **Previous** and **Next** move between operations, and
**Review**, from any operation, shows what the chosen fixes would do
before anything is saved:
the lines of the document that change and of each pipeline that
changes, numbered, with the unchanged lines around them, and the
pipelines' tests, run with the changes. **Apply** saves
the definition and the pipelines together; if a test fails, **Apply
anyway** saves them all the same. **Cancel** leaves everything as it was.

The fixes work on the saved definition and the saved pipelines, so
**Fix drifts** waits while the definition has unsaved changes, and is not
offered on the **Live** side, which shows what releases serve.

What each fact can be fixed with:

- **Name** and **Summary**: the `operationId` or `summary` takes the
  pipeline's name or description, or the pipeline takes the
  definition's. Renaming a pipeline keeps the pipelines that call it
  working.
- **Request body** and **Responses**: the definition takes the schema
  the pipeline's **Validate JSON** step checks, or the pipeline's
  **Validate JSON** step becomes a [**Validate API
  definition**](plugin-validate_api.md) step that checks the body against
  this definition, so the two cannot drift apart again. Where the pipeline
  checks nothing, a check can be added, but it is not suggested: requests
  or responses that pass today may then fail. A check that a shared,
  wrapping pipeline holds is not changed, since it checks other operations
  too.
- **Scopes** (not compared when the definition
  [checks access](#who-may-call-each-operation)), **Answers** and
  **Parameters** change the definition only:
  the scopes go on the operation's security scheme, a status the
  pipelines answer becomes a response, and a header or query parameter
  they read becomes a parameter.
- **Path parameters** have no fix: renaming them renames them for every
  operation under the path, and the pipeline's path decides what it
  matches.

A fact that cannot be fixed says why. The document keeps its comments,
except inside a part a fix rewrites. If the definition or a pipeline was
saved by someone else while the wizard was open, or someone has a pipeline
open with unsaved changes, nothing is saved and the wizard says why.

The [assistant](assistant.md) can do the same: it lists the fixes,
shows what the chosen ones would change, and asks before it applies
them.

## From a pipeline

A saved pipeline shows where it stands in the API definitions in an
**API** section: on the flow, in the **Pipeline** panel its card
opens, after its settings and its triggers, and in the Parallel layout
at the end of the Details column, after its triggers too. It lists the definitions whose hosts and
base path the pipeline answers:

- a definition with operations this pipeline answers names each one,
  **In step** or **Drift** with the number of facts that differ, as the
  definition's Drift tab shows them; press the definition's name to open
  it;
- a definition with operations this pipeline only wraps (another
  pipeline answers them) says which;
- a definition that has no operation for it says **Not in** that
  definition, with **Add to** it: that opens the definition's tab with
  the pipeline's operations added to its document, unsaved, as **Add to
  the definition** does from Drift; a definition that cannot take them
  says why instead.

When no definition covers the pipeline's host and path, the section says
so and offers **Generate one…**, which opens the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab's **Generate** with the
pipeline's host filled in, set to write only that pipeline, from its own
conditions and steps (switch to **Every pipeline under the hosts** for
the whole API). If the pipeline gives no operation, because it is private,
has no method or path template, or is not under the hosts or base path you
chose, the result says why. Its base path is a
guess from the pipeline's path: the segments up to the last `api`, `rest`
or version segment (`/shop/api/v1/orders` gives `/shop/api/v1`), or none;
change it before generating if the API starts elsewhere. The section reads the pipeline as saved, not a
draft's unsaved changes, when the pipeline opens and after each save; its
refresh button reads it again after a definition changes.

## Docs

The **Docs** tab shows the definition as browsable API docs: every
operation with its parameters, request body and responses, the schemas
they use, and the definition's [examples](#examples), each picked from
a list where it belongs. It shows what a
[**Serve API definition**](plugin-serve_api.md) step serves: the saved
definition, or a release picked under **Version**; text typed in the
**Document** tab and not saved yet is not in it. Its **Servers**
list names the definition's hosts with its base path, as
`https://api.example.com/v1`; a wildcard host is left out.

**Try it out** sends an operation's request as
[Replay](replay.md) does: through the proxy, so the tenant's pipelines
answer it, and recorded in the monitor. **Run in** above the docs picks
where it runs, as a Replay's **Environment** does: Live,
[Saved](variables-and-auth-profiles.md#saved-and-live), or, where
licensing covers [environments](variables-and-auth-profiles.md#environments),
another of the tenant's environments that runs on this installation. It
starts on the first environment that follows saves, which is Saved, the
first in every tenant's order, so under
[release control](pipelines.md#releases) a Try runs the saved pipelines
rather than what is live; pick **Live** to try what clients get. The line above the docs says what runs. It goes only to the
definition's hosts, takes a text body (no file uploads), and is there for
the roles that may replay requests. The docs follow
the app's light or dark theme. To publish the
same docs to the API's readers, put a
[**Serve API docs**](plugin-api_docs.md) step in a pipeline.

### The docs page

The docs can be read without opening the editor, by everyone who may
read the definition: **Docs** in the definition's opened row on the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab opens them, and
**Open in the docs** on an operation opens them at that operation. They
open as a Workbench tab of their own, with **Edit** in its footer for
whoever may change the definition. **Open as page** in the editor's
**Docs** tab opens them in a new browser tab, as a page whose address you
can share inside the app. They are the
same docs, with the same **Version** picker and **Try it out**, and the
page follows a save made elsewhere.

## The document

The **Document** tab holds the stored document in YAML, in a code
editor, as you wrote it: comments and the order of the keys stay. Its
schemas are referred to as `$ref: registry:<name>`. Pasting JSON turns it
into YAML, keys in their order: a whole document, or a part of one,
indented to where you paste it. **Format** lays the document out the
way the [schema editor's](pipeline-schemas.md) Format does, comments
kept; the assistant is asked to format a document it writes the same way
before it saves. **Save**, in the footer, saves the
document and the settings together; a document that is not YAML, is not
OpenAPI 3.1, or refers to a schema that does not exist is refused, with
the reason under the editor. So is a `registry:` reference written in
place of a whole response, parameter, header, request body, path or
callback: the registry holds schemas, so the reference goes under that
object's `schema`. A reference anywhere a schema goes counts, a
response's `default` included; one inside an `example` or `examples` is
an example's data and does not. A document holding named examples
(`examples:` under a parameter, body, response or header, or
`components.examples`) is refused: examples are kept apart from the
document, so re-import the file to move them out of it. A definition
saved before examples were kept apart may still hold some: it saves as
long as they stay as they are. A single `example` stays in the document,
and so do the examples of a part only a webhook or a callback uses.

**Find in document**, above the editor, marks every match of what you
type (any case) and shows which of how many is current: Enter goes to
the next, Shift+Enter to the previous, and Escape or the × clears it.
Ctrl+F (⌘F on a Mac) in the editor goes to it, taking the selected
text.

What you change and have not saved is a shared draft: anyone else who
opens the definition, and the [assistant](assistant.md), work in the
same one, and their changes appear in your tab as they make them. The
others in it are named under the heading. Your unsaved changes are
still there when you open the definition again. The assistant joins the
draft by itself when it has unsaved changes, so it reads what you see;
it saves only when you ask. Two people typing in the document's text at
the same moment overwrite each other's typing, as the text is sent as a
whole.

When someone saves the definition outside the draft while it has unsaved
changes, the tab says so and offers **Take theirs** (drop the draft's
changes and show the saved version, as **Discard** does) or **Keep mine** (save the draft over theirs, at once). Without unsaved
changes, the tab shows the saved version at once.

The editor completes the [`x-alternera-dependencies`](#libraries-a-definition-uses)
block: type `x` at the start of a line for the key, then pick a
namespace that has a release and one of its versions. The versions offered
are a `^` range from the newest release of each major version, then each
release on its own.

**Re-import from a file…** picks a new version of the file, and
**Re-import** reads it into the definition (the × beside the file's name
picks another): the document is replaced, and the schemas in the file are created or updated
under the namespace. A schema under the namespace that the new file no
longer has is kept and listed as **No longer in the file**: delete it on
the definition's **Schemas** tab once nothing uses it. The examples in
the file are created or updated the same way, and one the new file no
longer has is kept and listed under **Examples no longer in the file**.
An example whose operation, parameter, status or media type the new
document no longer has is kept too, but left out of what is written.

**Download** (for a `developer` or `tenant_admin`) writes the saved
document out as a YAML file that stands on
its own: each schema's text goes back under `components.schemas`, with
its comments, and the references to it point there again. Each example
goes back under its key, on the parameters, request body and responses
it names, the rest of the file as it was. Its `servers`
say the base path: the document's own are kept when they give the same
one, and otherwise replaced by the base path (or dropped, with none), so
the file imports with the base path the definition has now.

## Who may call each operation

An API definition can decide who may call each of its operations, in
the **Access** section of its row on the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab and on the **Access**
tab of the definition opened in the Workbench.

**Check every request to this API** turns it on. The proxy then checks
every request to one of the definition's hosts whose path is under its
base path, before any pipeline runs and whether or not a pipeline takes
the request. A path outside the base path is not this definition's to
check: with a base path of `/shop`, a request to `/admin` at the same
host goes on to the pipelines, whose own access settings decide, unless
another definition at that host covers it.

- The request must be one of the document's operations: its method and
  path. A `HEAD` counts as the `GET` at its path, and an `OPTIONS` at a
  path the document lists passes (a browser's preflight carries no
  credentials). Any other request is answered `403 Forbidden`. The base
  path is matched in any case (`/SHOP/users` is under `/shop`), the
  operation's path as written. An escaped letter, digit, `-`, `.`, `_`
  or `~` is read as the character (`/%73hop` is `/shop`). The host is
  read as the site reads it, its case and a trailing dot ignored
  (`shop.example.com.` is `shop.example.com`).
- A spelling that some servers read as a more specific operation is
  answered `403 Forbidden`. With `/users/{id}` and `/users/export` in
  the document, `/users/export;v=1` and `/users/EXPORT` match
  `/users/{id}` as written, but a server that drops path parameters (the
  part of a segment from its `;`) or ignores case serves
  `/users/export`. It is refused only where the two ask for different
  scopes. `/users/7;v=1` and `/users/Ada` are for no other
  operation and are checked as `/users/{id}`. Path parameters on the
  base path (`/shop;x/users`) are answered `403 Forbidden` too.
- A path an upstream could read as another path is answered
  `403 Forbidden` at any of the definition's hosts: one with a `.` or
  `..` segment (also with a `;` after it, `..;x`, which some servers
  read as `..`), an empty segment (`//`), a segment that is only path
  parameters (`/;x/`), a segment that decodes to `/` or `\`, or a `%`
  that starts no escape. A trailing slash is allowed.
- An operation whose security asks for nothing (no `security`, an empty
  list, or `{}`) is open to anyone.
- A requirement that names a scheme with no scopes, such as
  `bearerAuth: []`, lets in any signed-in client.
- Otherwise the client must hold one of the scopes ticked on its row.
  No signed-in client is answered `401 Unauthorized`, with the
  `WWW-Authenticate` challenge the site's own sign-in sends, a client
  without the scope `403 Forbidden`, each with the
  [error answer](pipelines.md#the-error-answer) of type
  `unauthenticated` or `forbidden`. No pipeline runs, and the exchange
  records the refusal.

With several definitions at one host, the one with the longest base path
the request is under decides. Off (the default), nothing is checked
here and each pipeline's own access settings decide.

### Scopes per operation

The grid has a row per operation and a column per scope. Ticking a box
lets a client with that scope call the operation, so a row reads "any
one of these". A row with no tick is open. **+ Scope** adds a column.
For example, a monitor that may call only the health check gets a
`health:read` scope ticked on `GET /health` alone, and a client that may
read users but not change them gets `users:read` on `GET /users` and
not on `PUT /users`.

The ticks are written into the document, as each operation's
`security`: one requirement per scope, under the document's security
scheme when it has exactly one, else under an OAuth 2 client-credentials
scheme named `alternera` that the save adds. A requirement of another
shape, such as two scopes that must both be held or a scheme with no
scopes, is shown under **Also** and kept as written, and a scope an
operation already asked for keeps its scheme. A save writes only the
rows whose ticks changed, in place, keeping the document's comments;
adding the scheme rewrites the whole text.

### Who holds each scope

Under the grid, each scope lists the **Groups** and **Clients** that
hold it, picked as in a pipeline's
[access settings](pipelines.md#who-may-run-a-pipeline). A client holds
a scope when it, or one of its [groups](members-and-clients.md#groups),
is listed. A client that signs in with a token also holds the scopes the
token carries. A group no active client is in is marked.

The holders are the tenant's and are not written into the document. An
export carries them, with clients by id, so in another tenant a client
shows as unknown until it is removed.

### Pipelines under the API

A request the definition lets in because the client holds a scope is
decided for the pipelines too: the access settings of the pipelines it
reaches are not checked. A request it lets in without a scope (an open
operation, a preflight, a requirement any signed-in client meets) still
meets the pipelines' own access settings.

A pipeline whose every request the definition covers (its host is one of
the definition's and its path is under the base path), and whose every
operation asks for a scope, needs no access settings of its own: its
**Access** section says **Covered by the API** and links to the
definition. Its card on the canvas carries a blue shield and the API's
name. Settings it already has are kept, unused. Where some of its
operations are open or let any signed-in client in, the section says so
and keeps the settings, which still apply to those. A pipeline the
definition covers only in part, such as one for every path at the host,
keeps its settings for the requests outside the API. In both cases the
card's shield is grey, and "(partly)" follows the name of an API that
covers it in part; hovering the shield says which. A covered pipeline whose path is none of the
document's operations is warned about: the API refuses everything it
would take. With [release control](pipelines.md#releases) on, a pipeline
is shown as covered only once the releases in force hold the
definition's access, Live's and those of every environment with
releases of its own; until then the section says so and the settings
decide.

Drift does not compare an operation's scopes with a covered pipeline's
access scopes, since the definition decides them.

### When it goes live

Turning the check on, the grid and the holders are part of the
definition's revision. Without [release control](pipelines.md#releases)
a save is in force on the next request. With it, the proxy checks what
the active release pinned, so a change is in force once a release that
holds it is activated; an [environment](variables-and-auth-profiles.md#environments) with releases
of its own checks what its release pinned.

## Settings

The **Settings** tab edits the name, namespace, description, labels and
hosts and base path that the dialog asked for. Labels are key-value pairs, as a
schema's.

## Revisions and history

A definition's revision counts the saves that changed its document (a
comment included), its hosts, its base path or its namespace, from 1. Each save also records the revision of
every schema its document reached then.

**History**, a tab of the definition's Workbench editor (or, from its
row in the list, a Workbench tab of its own), lists its saves, newest first, each with who made it and what it
changed. Tick two and press **Compare Selected** to see what differs,
the document's text line by line.
Tenant admins and developers can **Restore** a save: its document
becomes the definition's again, as a save of its own; the name, settings and hosts
stay. Above the button, an opened save lists the schemas whose body
differs today from the one it referred to, or that were deleted since,
each with a **Restore** of its own that saves that schema's text again as
a new revision of the schema. History needs the Workbench, and licensing
that covers version history.

## Releases

A revision changes with every save. A **release** gives one of them a
version that never changes: `1.4.0`, three numbers, major, minor and
patch. Raise the major version for a change that breaks the clients, the
minor version for an addition, the patch version for a fix. A schema
library is released the same way.

The definition's **Releases** tab lists its releases, highest version
first: the revision each was made from, who released it and when, its
notes, the library versions it took and how many schemas it holds. It
says when a release made now would differ from the newest one, and how:
a saved change of the definition's document or base path, but also a
schema of its namespace changed or added (by a re-import or in
[Schemas](pipeline-schemas.md)), which leaves the definition's revision as
it is, and a library it uses having a newer release its range takes. It
compares what a release would hold, not revisions: a change saved and then
saved back as it was (a file imported, then the original imported again)
is no change, and neither is a save of the hosts alone.
To release, save your changes first, fill in the version (the next minor
version is suggested; **Patch**, **Minor** and **Major** fill in the
others), add notes, and press **Release**. A version is released once:
releasing `1.4.0` again is refused.

A release keeps the document and every schema it reaches (at most 2,000),
with its body, and the definition's examples; an example changed since counts as a
difference too.
Later edits of the definition or of its schemas do not change it.

### Libraries a definition uses

A definition whose schemas refer to another namespace's
(`registry:common/Address` in the `shop` definition) says which release
of that library it was written against, at the top of its document:

```yaml
x-alternera-dependencies:
  common: ^2.1
```

Each entry is a namespace and a version range (see
[Version ranges](#version-ranges)). A release of `shop` takes
`common`'s schemas from the highest release of `common` that the range
matches, and the Releases tab lists the version it took. Releasing is
refused while a schema the document reaches comes from a namespace that
is not listed, while an entry says `draft`, or while no release of
`common` matches. Two definitions may depend on different versions of the
same library: each release holds its own copy.

### Draft, Active and Live

One version of each definition is in use at a time. The APIs list shows
three things per definition:

- **Draft**: the definition as it is saved, being edited. Requests in an
  environment that follows saves and pipeline tests check against it, so a new version can be tried
  before it is released. The list says when the draft has changes that
  are not in the Active version.
- **Active**: one release, exactly (`3.0.1`), that you choose with
  **Make active** on the definition's **Releases** tab. This is the one
  place to change which version the pipelines use.
- **Live**: the version live traffic checks against.

A [**Validate API definition**](plugin-validate_api.md) or
[**Serve API definition**](plugin-serve_api.md) step names the
definition and no version: it follows these three.

With [release control](pipelines.md#releases) on, a pipeline release
takes the Active version of every definition and keeps it. Live traffic
checks against the versions the active pipeline release kept, so making
another version active changes nothing live until the next pipeline
release, and rolling back goes back to the versions the older release
kept. A ready release keeps the versions it took when it was made; one
made active while it waits goes live with the release after it. The
release form lists the versions a release will use beside the ones live
now, and warns when a definition's draft has changes that are not in
its Active version: the release does not include them.

A pipeline release uses released versions only. It is refused while a
pipeline it holds names a definition that has no Active version (release
the definition and make a version active), or has a step that reads
`draft`. Turning release control on and a rollback are never refused.

Without release control, **Make active** is the switch: live traffic
checks against the new Active version on its next request. A definition
with no Active version is checked as it is saved.

Keep each major version as a definition of its own (`Orders API v2`,
`Orders API v3`), each with its own base path and its own Active
version, so both can be live side by side.

### Version ranges

A step can name a version of its own, in **Own version (rare)**. That is rarely
needed: it pins the step to a release whatever the Active version is. A
range picks the highest release it matches:

| Range | Matches |
| --- | --- |
| `1.4.2` | that release only |
| `^1.4` or `^1.4.0` | 1.4.0 and later, before 2.0.0 |
| `~1.4` or `~1.4.0` | 1.4.0 and later, before 1.5.0 |
| `1` or `1.x` | 1.0.0 and later, before 2.0.0 |
| `1.4` or `1.4.x` | 1.4.0 and later, before 1.5.0 |
| `*` | any release |
| `draft` | no release: the definition as it is stored now; a pipeline release refuses it |

A caret range on a version below 1.0.0 is narrower: `^0.4.2` stops before
0.5.0.

A [stored schema](pipeline-schemas.md#versions-of-a-schema) takes a range
after its name: `registry:shop/Order@^1.4`, which a Validate JSON step's
**Schema versions** writes for you. Under release control, a range picks
among the releases that existed when the active pipeline release went
live; without, a new release reaches every range that matches it on its
next request. A pipeline release pins every stored schema as it is saved,
so a schema reference without a version reads that pinned copy.
