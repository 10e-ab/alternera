---
title: Pipeline schemas
section: Traffic control
order: 12
summary: Store a JSON Schema once under a name and refer to it from every Validate JSON step that checks that shape, with revisions that releases pin.
verified: "0.9.0"
---

A **Validate JSON** step checks a body against a JSON Schema. When several
steps check the same shape (an order, a problem report), writing the
schema into each step means editing every copy when the shape changes. A
stored schema is written once, under a name, and each step refers to it.
Each schema belongs to the [API definition](api-definitions.md#schemas)
with its namespace, and is listed on that definition's **Schemas** tab:
open the definition from the
[**APIs**](app:/pipelines?pipelines_tab=apis) tab of the Pipelines page.

## Where schemas are

A definition's **Schemas** tab lists the schemas under its namespace, by
their short name (`Order` for `orders/Order`), each with its description,
its labels, its revision and what uses it: the steps of stored pipelines
that refer to it, each linked to its pipeline's flow, and the other
schemas that refer to it. A definition that only holds schemas opens on
this tab. Press a name to open the schema in a
[Workbench](workbench.md) tab; the schema's tab says
which definition holds it, and links back to it. The
[**APIs**](app:/pipelines?pipelines_tab=apis) tab counts each
definition's schemas, and lists apart, under **Schemas not in a
definition**, any schema saved without a namespace before every schema
needed one.

Tenant admins and developers add a schema with **New schema** on a
definition's **Schemas** tab, which puts it under that definition's namespace (you type
the short name after it), and change one in its tab; everyone else sees
it read-only. The schema's tab sits beside whatever else is open in the
Workbench, and the JSON Schema editor takes the height the fields above
it leave. **Save** in the footer saves it, **Discard** puts back
what is saved now, and **Close** with unsaved changes asks "Discard your
unsaved changes?" first. If someone saved the schema after you opened it,
**Save** refuses rather than write over their change: **Discard** loads
their version, and you make yours again. **Delete**, beside them, deletes it and
closes the tab. Schemas are edited in the Workbench only. The form takes:

- **Name**, set when the schema is made, after its definition's
  namespace. A name cannot change later, since steps and other schemas
  refer to it by name.
- **Description**, a line saying what the schema describes, at most
  1000 characters.
- **Labels**, key/value pairs to organize schemas by, such as
  `team: orders`. Type a key and a value and press **Add**; change a
  value in its row, or remove a label with its trash icon. A pair still in
  the new row when you save is saved with the schema. A schema has at most
  20 labels, each key and value at most 100 characters.
- **JSON Schema**, the schema written in YAML. It is kept as you write
  it: your comments and the order of the keys stay, in the editor, in
  History and in an export. It must be a map of keys. A new schema starts
  with an object schema in 2020-12.

The **JSON Schema** field is a code editor that knows JSON Schema:

- Where a schema's keys go, typing lists the keywords not yet written,
  each with what it does; a pick writes the keyword and its colon.
  Ctrl-Space opens the list anywhere.
- After `type:`, `format:` and `$schema:` it lists the values they
  take. After `$ref:` it lists the stored schemas as `registry:<name>`
  and this schema's own `$defs`.
- Pointing at a keyword shows what it does.
- As you type, it marks what is wrong or does nothing: YAML that does
  not read, a word that is no keyword, and a type that is none. Point at
  a mark to read it. The marks are a guide: **Save** checks the schema
  again and refuses what it cannot keep.
- Pasting JSON turns it into YAML, with the keys in the order the JSON
  had them: a whole schema, or a part of one, indented to where you paste
  it. A JSON schema saved through the MCP tools or an import is kept as
  YAML too.
- **Format** lays the YAML out the one way: two spaces of indentation,
  a list indented under its key, one space after a colon or a dash, no
  trailing spaces and one blank line at most. Comments, values, quotes
  and the order of the keys stay as written. YAML that does not read is
  left as it is, and so is a layout that formatting would change the
  meaning of; a line under the editor says which. Undo takes a format
  back. The assistant is asked to format a schema it writes the same way
  before it saves.

**Refer to it as** shows the reference to paste into a step, with a copy
button. On a saved schema it shares one line with its API definition and
its revision; its name is the tab's title.

A save reads the YAML and checks the schema as a step would read it: it
must build as a JSON Schema, every schema it refers to must exist, and it
may be at most 256 KiB as JSON, its text at most 512 KiB. A refused save
says why under the field.

## Names and namespaces

A name is one or more segments of letters, digits, `_`, `.` and `-`,
joined by `/`: `orders/Order`, `orders/v2/LineItem`. A segment has at
most 100 characters, a name at most 8 segments and 200 characters in
all. The part before the last `/` is the namespace, so two APIs that
both have an `Error` keep them apart as `orders/Error` and
`billing/Error`. A name is unique in its tenant.

A new schema needs a namespace: `Order` alone is refused. The
[API definition](api-definitions.md#schemas) with that namespace holds
the schema; a namespace without a definition gets one that only holds
schemas when its first schema is saved. Importing an OpenAPI file with an
`Order` component into a definition whose namespace is `orders` stores
the schema `orders/Order`. A schema saved without a namespace before this
rule keeps its name and still works; it is listed apart, as not in a
definition.

## Referring to a schema from a step

A Validate JSON step refers to a stored schema with a `$ref` whose value
starts with `registry:`:

```yaml
- plugin: validate
  configuration:
    schema:
      $ref: "registry:orders/Order"
```

The reference works anywhere a schema goes: as the step's whole
**JSON Schema** (`schema`), in one of its statuses under **By status**
(`schemas`), or inside a larger schema, for example as the `items` of an
array:

```yaml
- plugin: validate
  configuration:
    schemas:
      "200":
        type: array
        items:
          $ref: "registry:orders/Order"
      4XX:
        $ref: "registry:orders/Problem"
```

The step's own schema decides the JSON Schema version. A schema in draft
4 or 6 cannot hold a `registry:` reference; use 2020-12 or draft 7.

## A schema for a json parameter

A pipeline [parameter](pipelines.md#inner-parameters) of type `json` can
name a stored schema in its **Schema** field (`schema` in the
declaration), or carry a schema written in:

```yaml
parameters:
  - name: order
    type: json
    required: true
    schema: orders/Order
```

A Call step, a script's `pipeline.call`, a trigger or an inner pipeline
that passes a value which does not match fails with `input_error`, which
names the parameter and why but never shows the value. A default must
match the schema too, and the save refuses one that does not. A Call
step's or a trigger's input written as a plain value is checked the
same way when you save the step or the trigger, and Save refuses one
the schema does not take. A value with a `${…}` or `{{…}}` template is
only known when the call runs, and is checked then.

A source trigger passes each message as the input `message`; one that
does not match that parameter's schema is rejected without a run,
rather than retried. The message's body is the run's request body, so
hold it to a schema with a Validate step
([Pipeline triggers](pipeline-triggers.md)).

In the pipeline that declares the parameter, the template fields
suggest the fields the schema declares as `${input.<name>.<field>}`
(`${input.order.customer.email}`), up to four levels deep, after the
parameter itself. A schema the parameter names is read as it is now,
when the pipeline opens or changes.

A schema written in shows as **(inline schema)** in the editor, which keeps it
as it is; change it through the JSON:API, the MCP tools or an import.

## References between schemas

A stored schema may refer to other stored schemas the same way, so
`orders/Order` can take its lines from `orders/LineItem`. A reference may
lead back to where it started (an order whose `parent` is an order):
cycles work and are not unrolled. One step may reach at most 100 stored
schemas, directly and through each other.

## Revisions

A schema's revision counts the saves that changed its text, from 1, a
comment included. A save that changes only the description or the labels
keeps the revision. Every save is
kept, with who made it.

**History**, a tab of a saved schema's Workbench editor (or, from a
schema's row in the list, a Workbench tab of its own), lists the
schema's saves, newest first, each with who made it and what it changed since the save
before. Tick two saves and press **Compare Selected** to see what differs
between them, the text line by line. Tenant admins and developers can
**Restore** a save: its text, description and labels become the schema's again, as a
save of their own, so the restore is in the history too and a changed
text takes the next revision.
The name stays. Everyone else sees the history without Restore. History
needs the Workbench and version history.

A saved body reaches the steps that refer to it on their next request.
With [release control](pipelines.md#releases) on, live traffic reads the
revision of each schema that the active release pinned instead: a release
pins every schema of the tenant at the moment it is made, so a schema
edit reaches live traffic only with a new release, and a rollback brings
back the revisions its release was made with. Requests in an
environment that follows saves and [pipeline tests](pipeline-tests.md)
always read the newest revision.

## Versions of a schema

A schema belongs to the definition or library of its namespace, and is
released with it (see [API definitions](api-definitions.md#releases)). A
reference can name a release instead of the stored schema: put a version
range after the name.

```yaml
$ref: "registry:shop/Order@^1.4"
```

This reads `shop/Order` from the highest release of `shop` that `^1.4`
matches, together with every schema it refers to as that release holds
them, so later edits do not reach the step. Without a version, or with
`@draft`, the reference reads the stored schema as above. A pipeline
release pins the stored schema such a reference reads; see
[Version ranges](api-definitions.md#version-ranges).

A Validate JSON step's editor lists, under **Schema versions**, each
namespace its references name with the version they read, and suggests
that namespace's releases. A version typed there is written into every
reference of the namespace, in each status's schema too; `draft`, or
nothing, takes the version off. When the references name different
versions the field is empty until you type one. A namespace whose
definition has no releases says so, with a link to the definition, whose
**Releases** tab makes one.

## Deleting a schema

**Delete** on the definition's **Schemas** tab, or in the schema's Workbench tab, asks
first. A schema that a step or a parameter of a stored
pipeline, another schema, an API definition, a test or a pipeline test
refers to cannot be deleted: the refusal names what uses it, and the
**Used by** column lists it all. Change those first. A
revision that a release pinned keeps working for that release after the
schema is deleted.

## Test assertions

A body assertion of the `json_schema` kind, in a test or a pipeline test,
refers to a stored schema the way a step does: `{"$ref": "registry:orders/Order"}`
as the assertion's schema, or inside it. A save that names a schema the
registry does not hold is refused; a schema written into the assertion
itself is saved as it is.

Which revision an assertion checks against depends on what runs it:

- A pipeline test, the test editor's live preview and the re-check of a
  failed run read the newest revision, as the pipeline editor does.
- A mock's request assertions and a spy check live traffic, and read
  what live traffic reads: under release control, the revision the
  active release pinned.

An assertion whose schema cannot be read when it runs fails, and its
message names the schema. A release file carries the schemas its frozen
pipeline tests refer to, so the tests import with the release.
