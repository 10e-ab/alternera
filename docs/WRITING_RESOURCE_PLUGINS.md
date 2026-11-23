# Writing a resource package

A resource package adds reference data to the proxy: currencies, units of
measure, VAT codes, the codes one system uses for another's. You define each
kind of record as an Ash resource in a Mix project of your own, built on
`packages/alternera_resource_sdk`, and build the package into your proxy. The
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
      deps: [{:alternera_resource_sdk, path: "../alternera_resource_sdk"}]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
```

The SDK brings Ash, AshPostgres, AshJsonApi and AshPaperTrail. Inside a proxy
build they resolve to the proxy's locked versions.

Your package compiles before the proxy, so it cannot name a proxy module
(`AlterneraProxy.Repo`, `Accounts.User`, the proxy's policy checks). What a
resource needs from the proxy goes through `AlterneraProxy.Resource.Host`,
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
  ecto_repos: [AlterneraProxy.Resource.Repo],
  ash_domains: [MyResources]

if config_env() == :test, do: import_config("test.exs")
```

## The domain

One domain per package. Its `id` names the package everywhere: the Postgres
schema `resources_<id>`, the resource names `<id>.<resource>`, the REST
paths. It matches `^[a-z][a-z0-9_]{0,30}$` and must be unique in a build.

```elixir
defmodule AlterneraProxy.Resources.Finance do
  use AlterneraProxy.Resource.Domain, id: "finance"

  resources do
    resource AlterneraProxy.Resources.Finance.Currency
    resource AlterneraProxy.Resources.Finance.UnitOfMeasure
    resource AlterneraProxy.Resources.Finance.VatCode
  end
end
```

`sdk:` (default the current major, `AlterneraProxy.Resource.sdk_version/0`)
is the contract the package is written against; the proxy refuses to boot
with a package of another major. List only resources that
`use AlterneraProxy.Resource`: the domain adds each one's version resource by
its name.

## A resource

```elixir
defmodule AlterneraProxy.Resources.Finance.VatCode do
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resources.Finance,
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

`use AlterneraProxy.Resource` writes what the proxy relies on, and you do not
write it yourself:

- the table `resources_<package id>.<table>` on `AlterneraProxy.Resource.Repo`;
- attribute multitenancy on a private `tenant_id`, with a unique index on
  `(tenant_id, <primary key>)`. There is no
  foreign key to the proxy's tenants, because the resource data may live on
  a database of its own; the proxy deletes a tenant's records itself;
- the history: AshPaperTrail in snapshot mode with a version on delete, each
  version carrying the id of the user who made the change;
- the policies: the system and a super admin pass, everything but a delete
  needs the licence, a read needs any role in the tenant and a write needs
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

### `alternera_resource`

| Option | Required | Meaning |
|---|---|---|
| `label` | yes | the name in the UI and in `list_resources` |
| `description` | no | one sentence for lists and MCP |
| `list_fields` | yes | the grid's columns, in order; public attributes |
| `lookup_key` | no | the attribute a pipeline lookup, Lua, a CSV import and a reference select find a record by; an identity on it alone must make it unique |
| `expose api:` | no | JSON:API routes: `:index`, `:get`, `:post`, `:patch`, `:delete`, on the primary action of each type |
| `expose mcp:` | no | the action names the generic MCP tools may run |
| `cache` | no | `false` (default), `true` (60 000 ms) or `[ttl_ms: n]`: keep pipeline and Lua lookups in each node's memory |
| `screen` | no | a LiveComponent shown in place of the generated grid |

Nothing is exposed over REST or MCP unless listed. Turn the cache on for a
resource pipelines read on many requests: a lookup is then a memory read, a
write drops the record on every node at once, and the time-to-live bounds a
node that missed the drop. Without it every lookup is one indexed query.

A resource that breaks the contract does not compile; the error names the
resource and each rule it breaks (`AlterneraProxy.Resource.Verifiers` lists
them).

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
AlterneraProxy.Resource.Test.start_database!(AlterneraProxy.Resources.Finance)
ExUnit.start()
```

```elixir
# config/test.exs
config :alternera_resource_sdk, AlterneraProxy.Resource.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "my_resources_test",
  pool: Ecto.Adapters.SQL.Sandbox
```

```elixir
defmodule AlterneraProxy.Resources.FinanceContractTest do
  use AlterneraProxy.Resource.Test.Contract

  resource_package_contract AlterneraProxy.Resources.Finance,
    samples: %{
      AlterneraProxy.Resources.Finance.Currency => %{code: "SEK"},
      AlterneraProxy.Resources.Finance.VatCode => %{code: "SE25", country_code: "SE", rate: Decimal.new("25")}
    }
end
```

For each resource it checks the contract's rules, finds the migrations and
snapshots, creates, reads, updates and deletes records in two stand-in
tenants and keeps them apart, finds a version with its actor for every
write, refuses writes without `tenant_admin` and reads without the licence,
checks that a cached resource reports its writes, and refuses a create and
an update whose reference names another tenant's record, on the field. `samples:` gives the
values the kit cannot guess from the types, such as a string with a `match:`
pattern. `AlterneraProxy.Resource.Test.Host` is the stand-in host:
`put_licensed(false)` turns the licence off for a test.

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
use AlterneraProxy.Resource.Domain, id: "finance", docs: "../../../docs/user.md"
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

config :alternera_proxy, :resource_domains, [AlterneraProxy.Resources.Finance]

config :alternera_proxy, :plugin_deps, [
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

- **Stable:** `use AlterneraProxy.Resource` and `use AlterneraProxy.Resource.Domain`,
  the `alternera_resource` options, the contract kit, and what the proxy
  builds from a definition.
- **Provisional:** `AlterneraProxy.Resource.Host` and the SDK's modules
  under it, which the proxy implements and a package does not call.
