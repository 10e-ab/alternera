---
title: Resources
section: Tenant administration
order: 40
summary: Reference data, such as currencies, units of measure and VAT codes, that resource packages built into the proxy define and that each tenant keeps its own records of, with history, CSV import and export.
verified: "0.9.0"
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
**API** beside the record buttons opens the resource's REST operations in
the interactive API browser at `/api/json/swaggerui`, for a resource its
package offers over the API (see [The API](api.md)), with the current
tenant already filled into each operation's `tenant_id` when you try it.

### Searching

The search panel above the table has two tabs, as the
[**Search**](app:/search) page's has. Below either, a line says how many
records show of how many match, with **Clear** and **Search** on the right.

- **Search** looks for the text you type in the columns **Search in**
  names, and shows a record when any of them matches. A text column matches
  when it contains the text, ignoring case; a column that refers to another
  resource matches when the referred record's key contains it; a yes/no or
  choice column matches its value or its label; a number or date column
  matches when the text is that value exactly. **Search in** starts with the
  key and the text columns of the table.
- **Advanced Search** builds a query from conditions, as the
  [**Search**](app:/search) page does: each condition picks a column, an
  operator that fits the column (contains, starts with, equals, greater
  than, is one of, …) and a value; conditions combine with AND or OR, groups
  nest, NOT turns a group around, and a condition can be switched off
  without removing it. **Search** runs the query. A condition whose value
  does not fit its column, such as a word for a number, is named above the
  table and nothing is searched until you correct it. "Does not equal" and
  "does not contain" also show the records that leave the column empty.

The search, the sort, the view and the page are in the address, so a link
or a reload shows the same records.

### Saved searches

Saved searches belong to **Advanced Search**, as on the Search page. **Save**
keeps what the page shows under a name: the query, the sort, the view and
its grouping, and the table's column layout. **Load** lists them; pick one
to show it again. Its name shows beside the buttons, marked "(modified)"
when what shows has changed since, and **Update** keeps the changes in it.
**Save as new…** in **Load** saves a copy under another name, **New**
starts over, and **Delete** in **Load** removes your own saved search.
A saved search is yours; with sharing available you can share it with the
tenant's members, who can use it but not change or delete it. Saved
searches belong to their resource and are not listed on the Search page.
An assistant can search a resource, and save, run and change these
searches, through the [MCP tools](mcp.md#searching-resources).

### Table and tree

- Click a column heading to sort by it, again to reverse the order.
- **Columns** chooses which columns the table shows, in which order, and
  their widths, and can save that as a named layout, shared with the tenant
  if you like, as the Search page's tables do. The pencil at the end of a
  row edits the record. A row expands to show every field of the record,
  with **Edit**, **History**, the package's record actions and **Delete**
  at the top right, as an open test on **Tests** has them; a narrow panel
  gathers them in an **Actions** menu.
- The table shows a page of records at a time; move between pages below it.
- **Tree** groups the records by a column, and within each group by the
  next: **Organize by** adds a level, drag the levels to reorder them, and
  each group shows its value and how many records it holds; records that
  leave the column empty are under "(no *column*)". The tree starts grouped by
  the first column that refers to another resource. It reads at most 1,000
  records of the search and says so when there are more; narrow the search
  to see the rest.

Every member of the tenant can read the records. Creating, editing,
deleting, restoring and importing need the tenant administrator role, and
the buttons for them are shown only to administrators.

## A package's own screens and actions

A resource package can add to the generated page, or replace it:

- **Actions**: buttons the package adds. One that acts on the resource sits
  beside **Export CSV**; one that acts on a record is among the
  buttons of the record's open row; one that acts on several records also sits in the toolbar as
  its name and the number of records the search matches, and runs on all
  of them, up to 5000: narrow a search that matches more. An action
  runs in a dialog, which asks first for any input or confirmation and
  then shows how it went, naming any record it failed on. One that asks
  for input stays open for another run with other values (another
  conversion), on the record as the first run left it; on several
  records it runs once. **Close** ends it. Close it while it runs, or move to
  another page, and a notification says how it went instead.
  On one record the dialog starts from the record's values; empty a field
  to clear it.
  Most actions change records and are offered to a tenant administrator
  only; one that only reads is offered to everyone.
- **Columns and panels**: a column the package draws its own way, and
  panels about a record that show when you open its row.
- **Views**: other ways to show the records beside **Table** and
  **Tree**, such as cards or a chart. A view shows what the search matches,
  and says so when there are more records than it shows.
- **A screen of its own** in place of the table.
- **Pages**: a package's own pages, listed as buttons under the package on
  [**Resources**](app:/resources).
- **Workbench tabs**: tools that stay open in the Workbench beside
  whatever page you go to next, opened from a button under the package,
  in a resource's toolbar, or from a view.

What each package adds is described on its own page of this guide, under
Resource packages. Whatever a package draws, the records stay the tenant's
own and the same rules decide who may change them.

## Creating and editing a record

**New record** opens a form with a field per attribute the resource lets you
set, and **Edit** in a record's row opens the same form filled in. A field
that refers to another resource's record is a list of that resource's
records, shown by their key. Saving checks the record the way the resource
defines it: a missing required field, a value outside its range, a key
another record already has, or a reference to a record that does not
exist is shown on the field it concerns, and nothing is saved.

A field the form cannot edit, such as a nested structure, is shown read-only
and named under the form; the API and MCP tools still carry it. Outside the
page, in the API, the MCP tools and pipelines, a field that refers to
another record is named by that record's key: a unit's base unit is
`base_unit_code`, with the base unit's code as its value.

**Delete** removes a record. When other records still refer to it, the
delete is refused and the message names the first five of each resource
in key order, then how many more there are (past twenty it says "15+
more"), so you can change or delete those first.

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
A text that starts with `=`, `+`, `-`, `@`, a tab or a carriage return
is written with a leading `'` so a spreadsheet shows it as text rather
than running it as a formula; importing the file takes the `'` off
again. It needs the `developer` or `tenant_admin` role.

**Import CSV** reads a `.csv` file of at most 5 MB with the same header
(the `id` column is ignored, and a column may be left out). Before anything is saved, a preview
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

`resources.run` runs one of a resource's own actions, such as a
conversion, with a table of its inputs, and returns what the action
answers as a table:

```lua
local c = resources.run("finance.exchange_rate", "convert", {amount = "100", from = "SEK", to = "EUR"})
```

Only the actions the resource opens to its REST API run this way; one it
does not open, or input it refuses, stops the script with
`resource_error`, saying why. A script runs them on the pipeline's
behalf, so an action that stores records (the finance package's
`record_rates`) stores them whoever's request the pipeline is serving.
A preview stores nothing: there such an action does not run, and
`resources.run` returns `nil`; an action that only reads (`convert`)
runs as usual.

A record that refers to another one names it by that record's key, as
the API and the MCP tools do: a unit of measure's base unit is
`base_unit_code` (`"KG"`), and an exchange rate's currencies
`base_currency_code` and `quote_currency_code`.

Lookups read the current tenant's records. A resource that keeps a cache
answers repeated lookups from memory; an edit reaches the cache at once.

## When the licence does not include resources

Resources are behind the licensing gate. Without it the page, the API and
the MCP tools are not available, but the records stay in the database and
come back when the licence includes the feature again. A pipeline can
still hold a [Resource lookup](plugin-resource_lookup.md) step, which
fails with `resource_error` when it runs.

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
