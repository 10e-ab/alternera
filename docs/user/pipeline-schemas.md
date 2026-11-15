---
title: Pipeline schemas
section: Traffic control
order: 12
summary: Store a JSON Schema once under a name and refer to it from every Validate JSON step that checks that shape, with revisions that releases pin.
verified: "0.1.0"
---

A **Validate JSON** step checks a body against a JSON Schema. When several
steps check the same shape (an order, a problem report), writing the
schema into each step means editing every copy when the shape changes. A
stored schema is written once, under a name, and each step refers to it.
The tenant's schemas are on the [**Schemas**](app:/pipelines?pipelines_tab=schemas)
tab of the Pipelines page.

## The Schemas tab

The tab lists the tenant's schemas by name, each with its description,
its revision and what uses it: the steps of stored pipelines that refer
to it, each linked to its pipeline's flow, and the other schemas that
refer to it.

The list has a **Tree** view and a **Table** view, as the tests list
does. The Tree groups the schemas by their labels: **Organize by:** shows
the label keys it groups by, in order, each a pill you can drag to change
the order or remove with its cross, and **+ Add level** adds a key some
schema carries. Until you pick, it groups by the first key in alphabetical
order. A schema without a value for a level sits under "(no *key*)" at the
end of that level. The Table lists every schema in one table, its labels
as pills. The view, the keys and the groups you opened stay in the page's
address, so a reload or a shared link shows the same list.

Tenant admins add a schema with **New schema** and change one with
**Edit**; everyone else sees the list read-only. Both open the schema in
a [Workbench](getting-started.md#the-workbench) tab, beside whatever else
is open there, where the JSON Schema editor takes the height the fields
above it leave. **Save** in the footer saves it, **Discard** puts back
what is saved now, and **Close** with unsaved changes asks "Discard your
unsaved changes?" first. If someone saved the schema after you opened it,
**Save** refuses rather than write over their change: **Discard** loads
their version, and you make yours again. **Delete schema** at the bottom deletes it and
closes the tab. With the Workbench switched off, the form opens in a
dialog instead. The form takes:

- **Name**, set when the schema is made. A name cannot change later,
  since steps and other schemas refer to it by name.
- **Description**, a line saying what the schema describes.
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

**Refer to it as** shows the reference to paste into a step, with a copy
button.

A save reads the YAML and checks the schema as a step would read it: it
must build as a JSON Schema, every schema it refers to must exist, and it
may be at most 256 KiB as JSON, its text at most 512 KiB. A refused save
says why under the field.

## Names and namespaces

A name is one or more segments of letters, digits, `_`, `.` and `-`,
joined by `/`: `Order`, `orders/Order`, `orders/v2/LineItem`. The part
before the last `/` is a namespace, so two sets of definitions that both
have an `Error` keep them apart as `orders/Error` and `billing/Error`. A
name is unique in its tenant.

An [API definition](api-definitions.md) keeps the schemas of its OpenAPI
document under its own namespace: importing a file with an `Order`
component into a definition whose namespace is `orders` stores the schema
`orders/Order`, and the definition shows in the schema's **Used by**.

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
        $ref: "registry:Problem"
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

A Call step, a script's `pipeline.call`, a schedule or an inner pipeline
that passes a value which does not match fails with `input_error`, which
names the parameter and why but never shows the value. A default must
match the schema too, and the save refuses one that does not. A schema
written in shows as **(inline schema)** in the editor, which keeps it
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

**History**, on a schema's row in the list and in the footer of its
Workbench tab, opens the schema's saves in a Workbench tab of their own,
newest first, each with who made it and what it changed since the save
before. Tick two saves and press **Compare Selected** to see what differs
between them, the text line by line. Tenant admins can **Restore** a
save: its text, description and labels become the schema's again, as a
save of their own, so the restore is in the history too and a changed
text takes the next revision.
The name stays. Everyone else sees the history without Restore. History
needs the Workbench and version history.

A saved body reaches the steps that refer to it on their next request.
With [release control](pipelines.md#releases) on, live traffic reads the
revision of each schema that the active release pinned instead: a release
pins every schema of the tenant at the moment it is made, so a schema
edit reaches live traffic only with a new release, and a rollback brings
back the revisions its release was made with. Preview traffic and
[pipeline tests](pipeline-tests.md) always read the newest revision.

## Deleting a schema

**Delete** in the list, or **Delete schema** in the Workbench tab, asks
first. A schema that a step or a parameter of a stored
pipeline, or another schema, refers to cannot be deleted: the refusal names what uses
it, and the **Used by** column lists it all. Change those first. A
revision that a release pinned keeps working for that release after the
schema is deleted.

## Test assertions

A body assertion of the `json_schema` kind, in a test or a pipeline test,
cannot refer to a stored schema yet: write the schema into the assertion
itself.
