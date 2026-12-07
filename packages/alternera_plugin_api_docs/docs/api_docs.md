---
title: Serve API docs
section: Pipeline plugins
order: 17
summary: Pipeline plugin that answers with a browsable docs page of the tenant's API definitions, examples included.
verified: "0.9.0"
---

A **Serve API docs** step answers the request with a web page that shows
the tenant's [API definitions](api-definitions.md) as browsable API docs:
every operation with its parameters, request body and responses, the
schemas they use, and the definition's examples. It runs in Before and
answers instead of the upstream. Add one to a pipeline from
[**Pipelines**](app:/pipelines).

Give the step a pipeline of its own with method GET and a path such as
`/docs`. The page is then served the way the pipeline serves everything
else: its sign-in decides who may read the docs, release control decides
which releases live traffic shows, and each request is recorded like any
other. The page loads its script and style sheet from its own path, with
`?alternera-api-docs=<file>` in the query, so match the path with
**Equals without query params** or **Starts with**, not **Equals with
query params**. The page asks nothing of any other site.

```yaml
- plugin: api_docs
  configuration:
    api_definitions: [Orders API, Payments API]
    api_definitions_version: ^1
    try_it_out: false
    title: Shop APIs
```

**API definitions** (`api_definitions`) is **All**, the default, or
**Some**: the definitions on the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab that the page shows.
Under Some at least one stays ticked; pick All for every definition.
With All, a definition added later shows up without a change to the
step. A save refuses a name the tenant has no definition of, and a
definition the step names cannot be renamed or deleted.

**Version** (`api_definitions_version`) says which version of each
definition the page shows. Empty shows each one's newest release and
leaves out a definition that has none yet; a version range such as `^1`
shows the highest release that matches (see
[Version ranges](api-definitions.md#version-ranges)); `draft` shows the
definitions as they are stored, which suits a test site. A pipeline
release refuses `draft`: it uses released API versions only. With
release control on, live traffic picks among the releases that existed
when the active pipeline release went live.

**Try it out** (`try_it_out`, on by default) lets a reader fill in a
request on the page and send it. It goes to the definition's servers, or
its base path on the same host when it names none, and through the
proxy like any other request. A server given as a path is shown with the
page's own host: on `http://api.example.com/docs`, a base path of `/v1`
reads `http://api.example.com/v1`. Turn it off for docs that should only
be read.

**Title** (`title`) is the page's title, at most 200 bytes, **API docs**
when empty.

## Which definitions a page shows

The step looks at the host and path of the request. When the host is one
of a definition's hosts (its reverse site's hostnames, for a definition
that follows a site; `*.example.com` covers the hosts under
example.com) and the path is under its base path, the page shows that
definition alone: on `api.example.com`, `/v1/docs` shows the definition
at `/v1`. A definition without a base path is never picked this way. When several match, the longest base path wins.
Any other path, such as `/docs` on a host of its own, shows every
definition the step holds, with a picker at the top; `?api=<name>` in the
link opens the page on that one, and the picker keeps the choice in the
link.

## What the page shows

Each definition is shown as **Serve API definition** serves it: its
whole OpenAPI document with the registry schemas it refers to, and its
[examples](api-definitions.md#examples) on the parameters, request
bodies and responses they belong to, where the reader picks them from a
list. A [schema library](api-definitions.md), which has no operations,
shows the schemas under its namespace: those its release holds, or the
registry's for a draft. The page is light or dark as the reader's
system is set, until they pick one with the button at the top right,
which the browser remembers. The step reads the definitions when its pipeline is prepared, not
on every request; saving or releasing a definition makes the next
request read them again.

## Recording

The page and its files are recorded like any other answer. The script
the page loads is about 1.8 MB, asked for once per browser: each file's
link carries a hash of its content, so a browser keeps it for a year and
asks again only when the file changes. To record only the start of such
large answers, set **Large bodies** to `truncate` in a
[Configuration](pipelines.md#the-configuration-plugin) step before it.
