---
title: Resources
section: Tenant administration
order: 40
summary: Reference data, such as currencies, units of measure and VAT codes, that resource packages built into the proxy define and that each tenant keeps its own records of, with history, CSV import and export.
verified: "0.1.0"
licensed: resources
---

Resources hold the small, curated reference data integrations keep
needing: currency codes, units of measure, VAT codes, the codes one system
uses for another's. A developer defines each kind of resource in a resource
package that is built into the proxy; the package fixes its fields, what is
required, what must be unique and what refers to what. Each tenant keeps its
own records, and you work with them here without writing code.

Which resources exist depends on the packages your installation is built
with. The first-party finance package (Currencies, Units of measure, VAT
codes) is one of them when the installation lists it. Each package has a
page of its own in this guide, under Resource packages, describing its
resources and their fields; the question mark beside a resource's name
opens it.

## The Resources page

[**Resources**](app:/resources) in the top navigation lists the resources of
the current tenant, grouped by package, each with its number of records.
Open one to see its records in a table with the columns the resource names.

- **Filter** narrows the table by a field: equal to a value, or containing
  it for text, which ignores case.
- Click a column heading to sort by it, again to reverse the order.
- The table shows a page of records at a time; move between pages below it.

Every member of the tenant can read the records. Creating, editing,
deleting, restoring and importing need the tenant administrator role, and
the buttons for them are shown only to administrators.

## Creating and editing a record

**New record** opens a form with a field per attribute the resource lets you
set, and **Edit** in a record's row opens the same form filled in. A field
that refers to another resource's record is a list of that resource's
records, shown by their key. Saving checks the record the way the resource
defines it: a missing required field, a value outside its range, a key
another record already has, or a reference to a record that does not
exist is shown on the field it concerns, and nothing is saved.

A field the form cannot edit, such as a nested structure, is shown read-only
and named under the form; the API and MCP tools still carry it.

**Delete** removes a record. When other records still refer to it, the
delete is refused and the message names them, so you can change or delete
those first.

## History

**History** on a record lists every change to it: who made it, when, and
what changed. Select two versions and **Compare** them to see the
differences side by side.

An administrator can **Restore** an earlier version. A restore is saved as a
new change: it is checked like any edit, so one that would clash with
another record's key or refer to a deleted record is refused with the
field's error, and it appears in the history itself. A deleted record keeps
its history, and restoring its last version brings it back.

## Importing and exporting CSV

**Export CSV** downloads the tenant's records of the resource: a header row
with the attribute names, then a row per record. A field that refers to
another resource's record holds that record's key, not its internal id.

**Import CSV** reads a file with the same header (the `id` column is
ignored, and a column may be left out). Before anything is saved, a preview
shows each row with what it will do: create a record, or update the record
that already has the row's key. Rows with errors are marked with their line
number and the errors.

Importing saves every valid row and reports the rest by line number; a
failing row changes nothing. A row may refer to a record an earlier row of
the same file creates, so a base unit and the units built on it can come in
one file; a row that refers to a record whose own row failed fails too.
Errors that only saving finds, such as two rows with the same key, show in
the import's report rather than in the preview.

## In pipelines

A pipeline reads a record by its lookup key, such as a VAT code by its code,
with a [Resource lookup](plugin-resource_lookup.md) step. A script reads one
with `resources.get`:

```lua
local vat = resources.get("finance.vat_code", req.json.vat_code)
if vat then
  req.json.vat_rate = vat.rate
end
```

`resources.get` returns the record as a table, or `nil` when no record has
the key. Any other failure, such as an unknown resource name, a resource
without a lookup key or a read that failed, stops the script with the error
type `resource_error`, which a try can catch by name.

Lookups read the current tenant's records. A resource that keeps a cache
answers repeated lookups from memory; an edit reaches the cache at once.

## When the licence does not include resources

Resources are behind the licensing gate. Without it the page, the API and
the MCP tools are not available, but the records stay in the database and
come back when the licence includes the feature again.

A licence that adds resources while the proxy runs takes effect at its next
restart: until then the page says a restart is needed, and the API, the MCP
tools and lookups act as if the licence did not include them.

## Packages that left the build

When an installation is rebuilt without a resource package, its records
are not deleted: rebuilding with the package again brings them back. A super
admin sees such packages on the **Resource packages** tab of the
[**Admin**](app:/admin?admin_tab=resource_packages) page, with each table
and its number of rows, and can drop one for good by typing the package's
id to confirm.
