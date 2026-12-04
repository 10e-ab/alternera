# Writing a resource package

A resource package adds reference data to the proxy: currencies, units of
measure, VAT codes, the codes one system uses for another's. You define each
kind of record as an Ash resource in a Mix project of your own, built on
`alternera_resource_sdk` from the SDK's repository,
[alternera-sdk](https://github.com/10e-ab/alternera-sdk) (Apache License
2.0), and build the package into your proxy. The
proxy then gives every tenant its own records of it, with a page in the UI
(grid, form, history, CSV), JSON:API routes, MCP tools, a pipeline step and a
Lua function, and includes it in tenant export and import. You write no UI.

There is no loading at run time: a resource's shape is code, versioned in
your repository, and changes only with a rebuild and a migration. The
feature is behind the licensing gate (`resources`).

The first-party package `packages/alternera_resources_finance` (Currency,
Unit of measure, VAT code) is the worked example below.

## The project

```elixir
# mix.exs
defmodule MyResources.MixProject do
  use Mix.Project

  def project do
    [
      app: :my_resources,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: [{:alternera_resource_sdk, "~> 0.9.0"}]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
```

The packages go to Hex with the 0.9.0 release. Until then, name the SDK in
its repository at the release tag (private until the release, so this needs
read access to it): `{:alternera_resource_sdk, git: "https://github.com/10e-ab/alternera-sdk.git",
tag: "v0.9.0", subdir: "alternera_resource_sdk"}`; a package with a UI of its
own adds `alternera_resource_ui` the same way.

The SDK brings Ash, AshPostgres, AshJsonApi and AshPaperTrail. Inside a proxy
build they resolve to the proxy's locked versions.

Your package compiles before the proxy, so it cannot name a proxy module
(`Alternera.Repo`, `Accounts.User`, the proxy's policy checks). What a
resource needs from the proxy goes through `Alternera.Resource.Host`,
which the proxy implements.

`config/config.exs` needs the proxy's `config :ash` keys, so the package
compiles and behaves as it will inside the proxy, and the repo and domain for
`ash.codegen`:

```elixir
import Config

config :ash,
  default_string_length_count: :codepoints,
  default_actions_require_atomic?: true,
  bulk_actions_default_to_errors?: true,
  policies: [no_filter_static_forbidden_reads?: false]

config :my_resources,
  ecto_repos: [Alternera.Resource.Repo],
  ash_domains: [MyResources]

if config_env() == :test, do: import_config("test.exs")
```

## The domain

One domain per package. Its `id` names the package everywhere: the Postgres
schema `resources_<id>`, the resource names `<id>.<resource>`, the REST
paths. It matches `^[a-z][a-z0-9_]{0,30}$` and must be unique in a build.

```elixir
defmodule Alternera.Resources.Finance do
  use Alternera.Resource.Domain, id: "finance"

  resources do
    resource Alternera.Resources.Finance.Currency
    resource Alternera.Resources.Finance.UnitOfMeasure
    resource Alternera.Resources.Finance.VatCode
  end
end
```

`sdk:` (default the current major, `Alternera.Resource.sdk_version/0`)
is the contract the package is written against; the proxy refuses to boot
with a package of another major.

`authorize:` says whether code may skip the resources' policies. With
`:always`, the default, every call is authorised and one that passes
`authorize?: false` is refused, so the policies decide whoever calls, your
own UI code included. Work your code does for the system (a scheduled
refresh) passes the system actor, `actor: %{system: true}`. `:by_default` is
Ash's own default, where a call may say `authorize?: false`; choose it only
when your code needs that. List only resources that
`use Alternera.Resource`: the domain adds each one's version resource by
its name.

## A resource

```elixir
defmodule Alternera.Resources.Finance.VatCode do
  use Alternera.Resource,
    domain: Alternera.Resources.Finance,
    id: "vat_code",
    table: "vat_codes"

  alternera_resource do
    label "VAT codes"
    description "VAT codes with the rate that applies in a country."
    list_fields [:code, :rate, :country_code, :valid_from]
    lookup_key :code
    expose api: [:index, :get, :post, :patch, :delete], mcp: [:read, :create, :update]
    cache true
  end

  attributes do
    uuid_primary_key :id
    attribute :code, :string, allow_nil?: false, public?: true
    attribute :rate, :decimal, allow_nil?: false, public?: true, constraints: [min: 0, max: 100]
    attribute :country_code, :string, allow_nil?: false, public?: true,
      constraints: [match: ~r/^[A-Z]{2}$/]
    attribute :valid_from, :date, public?: true
  end

  identities do
    identity :code, [:code]
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]
  end
end
```

`use Alternera.Resource` writes what the proxy relies on, and you do not
write it yourself:

- the table `resources_<package id>.<table>` on `Alternera.Resource.Repo`;
- attribute multitenancy on a private `tenant_id`, with a unique index on
  `(tenant_id, <primary key>)`. There is no
  foreign key to the proxy's tenants, because the resource data may live on
  a database of its own; the proxy deletes a tenant's records itself;
- the history: AshPaperTrail in snapshot mode with a version on delete, each
  version carrying the id of the user who made the change;
- the policies: the system and a super admin pass, everything but a delete
  needs resources to be available (in Alternera, the `resources` licence),
  a read needs any role in the tenant and a write needs
  `tenant_admin`. Policies of your own go after these and can only narrow
  access;
- every `belongs_to` matched on the tenant: the foreign key is
  `(<ref>_id, tenant_id)` → `(id, tenant_id)`, so neither the database nor
  any surface lets a record name another tenant's, and such a write fails
  with "names no record of this tenant" on the field;
- a delete the database refuses because other records refer to the record
  answers as a "referenced" error (409 over REST).

Give every attribute you want shown or edited `public?: true`, and a
`description`: the form, the API and the MCP tools show it. References
between your resources are ordinary `belongs_to`; declare a `reference` only
to change its `on_delete` (the default is `:restrict`) or name, and the SDK
adds the tenant match to it. A reference may point at a resource of another
registered package.

A reference to a resource with a `lookup_key` is named by that key outside
the proxy, never by the id it is stored as. For `belongs_to :base_currency`
to currencies keyed by `code` the SDK adds `base_currency_code`: a public
calculation the REST API, the MCP tools and pipelines show (and filter and
sort on) in place of `base_currency_id`, and an argument of every create
and update that accepts `base_currency_id`, which finds the currency by its
code in the tenant and sets the id; a code no currency has is an error on
that argument. The JSON:API document hides the id and the relationship. The
page and CSV files are unchanged: they already show the key. The target's
key is read when your resource compiles, so two resources that refer to
each other both ways cannot both be named this way.

### `alternera_resource`

| Option | Required | Meaning |
|---|---|---|
| `label` | yes | the name in the UI and in `list_resources` |
| `description` | no | one sentence for lists and MCP |
| `list_fields` | yes | the grid's columns, in order; public attributes |
| `lookup_key` | no | the attribute a pipeline lookup, Lua, a CSV import and a reference select find a record by; an identity on it alone must make it unique |
| `expose api:` | no | JSON:API routes: `:index`, `:get`, `:post`, `:patch`, `:delete`, on the primary action of each type, and the names of generic actions, each served at `<base>/<name>` and run by Lua's `resources.run` |
| `expose mcp:` | no | the action names the generic MCP tools may run; a read-only generic action here is a `calculation` that `run_resource_calculation` runs |
| `read_only_actions` | no | generic actions that change nothing (a conversion, a lookup): any role may run them, and the API serves them as a GET with the arguments in the query string; any other generic action is a POST and needs `tenant_admin` |
| `cache` | no | `false` (default), `true` (60 000 ms) or `[ttl_ms: n]`: keep pipeline and Lua lookups in each node's memory |
| `ui do … end` | no | the resource's own UI: a `screen`, cells, panels and actions (see [Your own UI](#your-own-ui)) |

Nothing is exposed over REST or MCP unless listed. A generic action is
one the resource declares with `action :name, type` and `run`; the
finance package's `ExchangeRate.convert` is one:

```elixir
expose api: [:index, :get, :convert], mcp: [:read, :convert]
read_only_actions [:convert]
```

answers `GET …/exchange_rate/convert?amount=100&from=SEK&to=EUR` and is the
MCP calculation `convert`. An exposed generic action that reads needs
`read_only_actions`, or it takes the role that writes. Turn the cache on for a
resource pipelines read on many requests: a lookup is then a memory read, a
write drops the record on every node at once, and the time-to-live bounds a
node that missed the drop. Without it every lookup is one indexed query.

A resource that breaks the contract does not compile; the error names the
resource and each rule it breaks (`Alternera.Resource.Verifiers` lists
them).

## Your own UI

The generated page (a table, a tree, a search, a form, history and CSV) is
where a resource starts, not where it has to end. A package can add its own
components to it, replace it, or add pages of its own, and write them as it
likes: they are Phoenix LiveView components, with the proxy's look a
function call away. The contract is the `alternera_resource_ui` package:

```elixir
# mix.exs
{:alternera_resource_ui, "~> 0.9.0"},
{:lazy_html, ">= 0.1.0", only: :test}
```

### What a resource declares

```elixir
alternera_resource do
  label "VAT codes"
  list_fields [:code, :rate, :active]

  ui do
    cell :active, MyPackage.UI.ActiveCell
    panel :usage, "Usage", MyPackage.UI.UsagePanel,
      description: "Where the code is used."

    action :deactivate, "Deactivate" do
      run :deactivate
      confirm "The code stays in the history but stops being offered."
      description "Stops offering the code without deleting it."
      visible {__MODULE__, :active?}
    end

    action :recalculate, "Recalculate" do
      on :resource
      handler MyPackage.UI.Recalculate
      description "Recomputes the rates from the source."
      argument :as_of, :date, allow_nil?: false
    end
  end
end
```

| Declaration | Written as | Where it shows |
|---|---|---|
| `screen M` | `use Alternera.Resource.UI, :surface` | in place of the generated table, tree and search |
| `cell :field, M` | `use Alternera.Resource.UI, :slot` (`render/1` gets `value`, `record`, `field`, `ctx`; plain HTML, no LiveComponent) | the field's column, and the expanded row; a cell that raises is logged and the generated text shows instead |
| `panel :id, "Label", M, description:` | `use Alternera.Resource.UI, :component` (gets `record`, `ctx`) | the expanded row, mounted only once the row is open |
| `action :id, "Label" do … end` | an Ash action (`run :name`) or a handler (`handler M`, `use Alternera.Resource.UI, :handler`) | the toolbar (`on :resource`), each open record's buttons (`on :record`, the default, and `on :selection`), and **Label (N)** for every record the search matches (`on :selection`) |

A domain declares a page of its own:

```elixir
alternera_ui do
  page :overview, "Finance overview", MyPackage.UI.OverviewPage,
    description: "How many records each resource holds."
end
```

served at `/resources/<package id>/pages/<page id>` and linked under the
package on the Resources page. A page and a screen are the same thing to
write: a *surface*.

A view and a Workbench item:

| Declaration | Written as | Where it shows |
|---|---|---|
| `view :id, "Label", M, icon:, description:, limit:, reads_own:` | `use Alternera.Resource.UI, :component` (gets `records`, `count`, `truncated?`, `ctx`) | a button beside Table and Tree; the URL keeps it as `view=<id>`. It gets the records the search matches, up to `limit` (500); the page says when there are more, unless `reads_own: true` says the view reads what it shows itself and uses the records only to pick what to show. `:table` and `:tree` are the page's own and refused as ids |
| `workbench_item :id, "Label", M, description:` (in `ui`, or in the domain's `alternera_ui`) | `use Alternera.Resource.UI, :surface` | a Workbench tab, opened from a button in the resource's toolbar (or under the package on the Resources page) or from a component with `UI.open(ctx, {:workbench, :id, arg})` |

The finance package has three views (VAT codes **By country** and
**Rates**, units **By base unit**) and a Workbench item, the **Unit
converter**, which the units' By base unit view opens on a unit.

A Workbench item may implement `load(arg, ctx)` (`{:ok, state}`, given to
the component as `state`; `{:error, message}` opens nothing), `title(state)`
(the tab's title) and `request_close(state)` (`{:ask, question}` keeps the
tab open with the question), from `Alternera.Resource.UI.Surface`. Its
`put_params` go into the tab and the key a reload opens. It needs the
Workbench on; without it the buttons are not shown and `UI.open` says so.

The `ui` section also takes `field :attribute, M` (a form input) and
`form M` (the whole record form); the contract checks them, but the proxy
does not draw them yet.

The SDK refuses at compile time a cell or field that names no public
attribute, two declarations with one id, an action with both or neither of
`run` and `handler`, a `run` action with `argument`s (they come from the Ash
action), and a `run` Ash action of the wrong type (`:create` or a generic
action for `on :resource`, `:update` or `:destroy` for a record). A module
of the wrong kind, or one that is not there, is refused when the proxy
boots, and by the contract kit's `resource_ui_contract` in your tests.

### The context

Every component gets `ctx`, an `Alternera.Resource.UI.Context`: the
tenant, the actor, the package, the resource (nil on a page), the viewer's
time zone, whether the viewer may write (`can_write?`) and where the
component is mounted. The host builds it from the session, never from a
client's parameters. The actor is opaque: pass it on, never match on it.

Read and write through `Alternera.Resource.UI.Records` (`list`, `all`,
`get`, `create`, `update`, `delete`, `versions`, `restore`): the Resources page's
own way, so the policies decide, the history records the change and a
cached resource drops its key. Ash directly, with
`Alternera.Resource.UI.opts(ctx)`, is as allowed and reaches what those
do not. A package domain authorises every call: `authorize?: false` raises,
so a component cannot step round the policies by accident. Work on the
system's behalf takes `system_opts(ctx)`; use it for what the viewer did not
ask for, never to get past a refusal. `can_write?` only hides controls; the
policies decide at the write.

`list` reads one page (at most 200 records). `all` reads every record a page
at a time, up to `max:` (1000 by default), and answers `truncated?: true`
when there are more: say so on screen rather than leave the rest out unsaid,
as the finance package's Overview page and Conversions panel do.

### Surfaces

A surface is a LiveComponent that gets `id` (its root element's id),
`prefix` (put it before every id it draws), `ctx`, `params` and `arg`. A
LiveComponent cannot take messages or own the URL, so it asks the host:

| Call | Does |
|---|---|
| `UI.put_params(ctx, map)` | keeps the map in the URL (as `ui_<key>`, beside the generated page's search, sort and page, which stay); it comes back as `params`, every value a string. A value is a string, a number, an atom or nil; anything else raises in the component |
| `UI.notify(ctx, kind, text)` | a notification, `:info`, `:success`, `:warning` or `:error`, shown wherever the reader is; the one way a package sends one |
| `UI.subscribe(socket, topic)` / `UI.broadcast(ctx, topic, message)` | messages between the package's components, scoped to the package and the tenant, on every node; one arrives once, at each component that subscribed (pass its own `socket`), through `update/2` as `%{message: {topic, message}}`, until the reader leaves the page |
| `UI.set_title(ctx, text)` | the page's title |
| `UI.records_changed(ctx)` | the generated table reloads |
| `UI.open(ctx, {:resource, module} \| {:page, id})` | navigates there |

### Actions

An action with `run` runs that Ash action with the viewer's context; its
dialog asks for the action's public arguments and the attributes it
accepts. An action with `handler` calls `handle_action(id, target, input,
ctx)` with the `argument`s it declares, cast to their types, and answers
`{:ok, message}`, `{:ok, message, download: {name, iodata}}` or
`{:error, message}`; the message shows in the action's dialog, as a
success or an error, and `{:ok, message, open: target}` opens the target
and closes the dialog. The host sends no notification of an outcome: a
handler that wants one calls `UI.notify/3`. It runs in a task of its own,
so a slow call does not hold the page; what it asks of the host meanwhile
(`UI.notify/3`, `UI.open/2`) reaches the page when it is done. `target` is `:resource`, `{:record, record}` or
`{:selection, records}`; a selection runs the action once per record, so
each gets its own policy check and version, and the dialog names the
records that failed. An action with input stays open after its outcome
for another run, on the record as the run left it; one without, with a
`confirm`, or on a selection of several records, offers only Close. A `confirm` question and any input go in one dialog.
On one record (`{:record, record}`) the dialog starts from the record's
values for the inputs that are its attributes; for a `run` action an input
the reader empties is passed as nil, so the action clears it. On a
selection the inputs start blank, and a blank one leaves each record's
value as it is. If the reader moves to another resource while the dialog is
open, it closes; a run still going finishes and its outcome comes as a
notification, as it does when the reader closes the dialog while it runs.
An action is offered only to a viewer who may write, unless it says
`read_only true`, which only a `handler` action that changes nothing may
say; `visible {M, :fun}` decides per record.

Buttons of your own run an action through the same dialog:
`<.action_button ctx={@ctx} action={:deactivate} record={record}>` or
`<.actions ctx={@ctx} on="record" record={record} />`, which offers the
`on :selection` actions too, on that record alone, as the open record's buttons do.

### Look

`use Alternera.Resource.UI` imports `Alternera.UIKit` (`icon`,
`callout`, `badge`, `copy_button`, `disclosure`) and
`Alternera.Resource.UI.Components` (`button`, `card`, `empty`,
`value`, `record_table`, `actions`, `action_button`). The `alternera-*`
classes of the proxy's stylesheet (`alternera-card`, `alternera-btn`,
`alternera-table`, `alternera-input`, `alternera-segmented`) work in your
markup: `mix alternera.plugin_assets` adds a resource package's sources to
the Tailwind build. A status message is a `<.callout>`, never a tinted
block; an outcome says itself in words, not in colour alone.

### Testing it

```elixir
# test/test_helper.exs
Alternera.Resource.Test.start_database!(MyPackage)
Alternera.Resource.UI.Test.start!()
ExUnit.start()
```

```elixir
use Alternera.Resource.UI.Test

resource_ui_contract MyPackage

test "the overview picks a country", %{tenant: tenant} do
  ctx = ui_ctx(tenant, Alternera.Resource.Test.Host.actor([tenant]), package: "my")
  {:ok, view, _html} = live_ui(MyPackage.UI.OverviewPage, ctx)
  view |> element("#subject-country-SE") |> render_click()
  assert_receive {:resource_ui, {:put_params, %{"country" => "SE"}}}
end
```

`live_ui/3` mounts a component in a harness that plays the host: the
component's id is `subject`, notifications are drawn in `#harness-notifications`, and every
request to the host reaches the test as `{:resource_ui, request}`.
`run_ui_action/5` runs a declared action without the dialog. The finance
package is a worked example of each kind.

## Migrations

Generate them in the package with `ash.codegen`, never by hand and never with
`ecto.gen.migration`. Name the paths on the command line: a `priv:` in the
repo's config resolves against the SDK's directory.

```bash
mix ash.codegen initial --migration-path priv/resource_repo/migrations --snapshot-path priv/resource_snapshots
```

Commit both directories. Read the migration once: it creates the schema, each
table and its `_versions` table, the `(tenant_id, id)` keys, your identities
and your references, each matched on the tenant.
A change to a resource later is a new migration made the same way.

Codegen also writes an extensions migration (ash-functions, citext). On the
proxy's own database it changes nothing; on a resource database of its own it
is what installs them. Empty its `down` (`def down, do: :ok`): the one
codegen writes drops Ash's functions, which on the proxy's database the
proxy's own tables use, and the contract kit fails on a migration that
drops functions.

## Testing it

The SDK's contract kit tests a package with no proxy around, against a test
database of its own:

```elixir
# test/test_helper.exs
Alternera.Resource.Test.start_database!(Alternera.Resources.Finance)
ExUnit.start()
```

```elixir
# config/test.exs
config :alternera_resource_sdk, Alternera.Resource.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "my_resources_test",
  pool: Ecto.Adapters.SQL.Sandbox
```

```elixir
defmodule Alternera.Resources.FinanceContractTest do
  use Alternera.Resource.Test.Contract

  resource_package_contract Alternera.Resources.Finance,
    samples: %{
      Alternera.Resources.Finance.Currency => %{code: "SEK"},
      Alternera.Resources.Finance.VatCode => %{code: "SE25", country_code: "SE", rate: Decimal.new("25")}
    }
end
```

For each resource it checks the contract's rules, finds the migrations and
snapshots, creates, reads, updates and deletes records in two stand-in
tenants and keeps them apart, finds a version with its actor for every
write, refuses writes without `tenant_admin` and reads while resources are unavailable,
checks that a cached resource reports its writes, and refuses a create and
an update whose reference names another tenant's record, on the field. `samples:` gives the
values the kit cannot guess from the types, such as a string with a `match:`
pattern. `Alternera.Resource.Test.Host` is the stand-in host:
`put_available(false)` makes resources unavailable for a test, as the proxy
does when its licence lacks `resources`.

```bash
mix test
```

## The user guide page

The proxy's user guide gives every package a page, `resource-<package id>`
in its Resource packages section, with a reference generated from the
resources: each field with its type, limits, whether it is required and
its `description`; the lookup key and what is unique; what a resource
refers to; whether lookups are cached; the REST routes and MCP actions.
Each resource's page in the app links to it.

What the definitions cannot say, what the data means and how to use it,
goes in a page of your own, which the guide puts above the reference:

```elixir
use Alternera.Resource.Domain, id: "finance", docs: "../../../docs/user.md"
```

The path is relative to the domain's file; the file is read at compile time
and embedded in the domain. Its front matter:

```markdown
---
title: Finance resources
section: Resource packages
order: 10
summary: Currencies, units of measure and VAT codes, and how pipelines use them.
verified: "0.1.0"
---
```

It cannot name `licensed`: the resources licence gates it. Link to other
pages of the guide as `[Resources](resources.md)` and to the app as
`[**Resources**](app:/resources)`. The contract kit checks the front matter;
the proxy's build checks the rest. `packages/alternera_resources_finance/docs/user.md`
is the worked example.

## Building it into the proxy

List the domain in the git-ignored `config/plugins.exs`, beside any step
plugins, and the package under `:plugin_deps` when it is not already a
dependency of the proxy:

```elixir
import Config

config :alternera, :resource_domains, [Alternera.Resources.Finance]

config :alternera, :plugin_deps, [
  {:my_resources, git: "https://example.com/my_resources.git", tag: "v1.0.0"}
]
```

The finance package is a dependency of every proxy build already, so it needs
only the `:resource_domains` line.

```bash
mix deps.get
```

```bash
mix alternera.resources.migrate
```

`mix ecto.migrate` runs the packages' migrations after the proxy's, and a
release's `bin/migrate` does the same, each package into its own schema and
in the order the packages are listed. The proxy refuses to boot when a
listed module is not a package, a package id or resource name is used
twice, or the list differs from the one the build was compiled with.

## Removing a package

Take it out of `:resource_domains` and rebuild. Its schema, tables and
records stay in the database: nothing drops them, migrations included, and
putting the package back brings the records back. A super admin sees such a
package on the Admin page's **Resource packages** tab, with its tables and
row counts, and can drop it there by typing its id.

## What is promised

- **Stable:** `use Alternera.Resource` and `use Alternera.Resource.Domain`,
  the `alternera_resource` options, the contract kit, and what the proxy
  builds from a definition.
- **Provisional:** the UI contract (`alternera_resource_ui`, the `ui` and
  `alternera_ui` sections), at version 1 while the proxy grows the kinds it
  draws; a component checks `Alternera.Resource.UI.version/0`.
- **Provisional:** `Alternera.Resource.Host` and the SDK's modules
  under it, which the proxy implements and a package does not call.
