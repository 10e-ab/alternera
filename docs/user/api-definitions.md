---
title: API definitions
section: Traffic control
order: 13
summary: Keep an OpenAPI definition of each API the proxy serves, and see where it and the pipelines disagree.
verified: "0.1.0"
---

An API definition is an OpenAPI 3.1 document for an API the tenant runs
through the proxy, with the hosts it covers. The pipelines decide what the
proxy does; the definition says what the API should look like. Neither
changes the other: a drift report lists, per operation, which pipelines
handle it and where the two disagree. The tenant's definitions are on the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab of the Pipelines page.

## The APIs tab

The tab lists the tenant's definitions by name, each with its namespace
and description, its hosts (a reverse site's name, or the hosts it lists),
how many operations its document has, its revision and its labels. Tenant
admins add a definition in one of three ways:

- **New API** makes a definition with an empty document, titled with its
  name, for you to write in.
- **Import** reads an OpenAPI file, 3.0 or 3.1, JSON or YAML. A 3.0 file
  is converted to 3.1. The schemas under `components.schemas` become
  [stored schemas](pipeline-schemas.md) under the definition's namespace,
  and the document refers to them by name. What the import did shows
  above the list: the schemas it created, updated and left unchanged.
- **Generate** writes a document from the pipelines under the hosts you
  pick: an operation for every enabled pipeline, not private, with a method condition
  and a path template, with its path parameters and the request and
  response bodies its **Validate JSON** steps check. **Title** is the
  document's title, the name when you leave it blank. The pipelines it
  left out are listed above the table, each with the reason.

Each asks for the same settings: a **Name**, a **Namespace** (where the
definition's schemas live: `Order` under `orders` is the schema
`orders/Order`; no two definitions share one), a **Description** and the
**Hosts**. Under **Hosts**, **Reverse site** follows a
[reverse site](reverse-proxy.md#sites)'s hostnames as they change, and
**Hosts** lists them, one per line, each an exact host or `*.suffix` for
every name below the suffix.

With the Workbench on, a new definition opens in a Workbench tab of its
own, and every row has **Edit**, which opens it there, and **History**.
**Delete** asks first. The definition's schemas stay in the registry, and
a revision that a release pinned stays readable for that release. Everyone
else sees the list without the buttons that write.

## Drift

The **Drift** tab of a definition compares it with the pipelines under its
hosts. Each operation is tried as a request to the definition's first
host: its method, and its path with every parameter filled in. The
pipelines that match that request, in the order they run, are the
operation's **Pipelines**; the last is the one whose Implementation
answers. Press a pipeline's name to open it.

Each operation says how it is handled, in words and in colour:

- **One-to-one**: a pipeline matches this operation and nothing else (its
  one method, a path template of the same shape, and no other condition).
- **Covered**: the pipeline that answers matches more than this
  operation; the reasons are listed under it.
- **Not implemented**: no pipeline answers it. Tenant admins get
  **Create pipeline**, which opens a new pipeline for the operation: the
  definition's first host, the operation's method and its path as a
  template, named after its `operationId`. Nothing is saved until you
  save it.

For an operation a pipeline answers, the facts the two state are compared:
the path parameters, the request body's schema, the responses' schemas,
the name against the `operationId`, the summary against the pipeline's
description, and the scopes. Each is **Same**, **Differs**, **Only in the
definition** or **Only in the pipeline**, and an operation where any
differs, or that nothing implements, is marked **Drift**; otherwise **In
step**. A body counts on the pipeline's side only when a **Validate JSON**
step checks it and fails on a mismatch, before any step that changes the
body; the note beside it says when one is there but does not count, and
why.

The pipelines under the hosts that no operation reaches are listed last,
under **Pipelines the definition does not describe**.

The report is read when the tab opens and after a save; **Refresh** reads
it again after you change the pipelines. With
[release control](pipelines.md#releases) on, **Candidates** compares the
saved definition with the saved pipelines, and **Live** the definition and
the pipelines of the active release.

## The document

The **Document** tab holds the stored document as JSON, in a code editor.
Its schemas are referred to as `{"$ref": "registry:<name>"}`. **Save**, in
the footer, saves the document and the settings together; a document that
is not JSON, is not OpenAPI 3.1, or refers to a schema that does not exist
is refused, with the reason under the editor. If someone else saved the
definition since you opened it, the save is refused rather than written
over theirs; **Discard** reads it again.

**Re-import** reads a new version of the file into the definition: the
document is replaced, and the schemas in the file are created or updated
under the namespace. A schema under the namespace that the new file no
longer has is kept and listed as **No longer in the file**: delete it on
the [**Schemas**](app:/pipelines?pipelines_tab=schemas) tab once nothing
uses it.

**Download** writes the saved document out as a file that stands on its
own, its schemas back under `components.schemas`.

## Settings

The **Settings** tab edits the name, namespace, description, labels and
hosts that the dialog asked for. Labels are key-value pairs, as a
schema's.

## Revisions and history

A definition's revision counts the saves that changed its document, its
hosts or its namespace, from 1. Each save also records the revision of
every schema its document reached then.

**History**, on a definition's row and in the footer of its Workbench
tab, lists its saves, newest first, each with who made it and what it
changed. Tick two and press **Compare Selected** to see what differs.
Tenant admins can **Restore** a save: its document becomes the
definition's again, as a save of its own; the name, settings and hosts
stay. Above the button, an opened save lists the schemas whose body
differs today from the one it referred to, or that were deleted since,
each with a **Restore** of its own that saves that body again as a new
revision of the schema. History needs the Workbench and version history.

With release control on, a release pins every definition at its revision,
as it pins schemas: an edit is a candidate until the next release.
