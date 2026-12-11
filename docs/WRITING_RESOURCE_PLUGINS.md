# Writing a resource package

A resource package adds reference data to the proxy (currencies, units of
measure, VAT codes) as Ash resources in a Mix project of its own, built on
`alternera_resource_sdk`. The guide to writing one is in the SDK's
repository:
[Writing a resource package](https://github.com/10e-ab/alternera-sdk/blob/main/docs/writing-resource-packages.md).

This page keeps what is about this repository. The worked example is the
finance package, `alternera_resources_finance` (Currency, Exchange rate,
Unit of measure, VAT code), in a repository of its own,
[alternera-finance](https://github.com/10e-ab/alternera-finance); its user
guide page is that repository's `docs/user.md`.

## Building it into the proxy

List the domain under `resource_domains` in the git-ignored
`config/plugins.exs`, beside any step plugins, and the package under `deps`
when it is not already a dependency of the proxy (`mix alternera.plugin add`
writes the dep):

```elixir
%{
  deps: [{:my_resources, git: "https://example.com/my_resources.git", tag: "v1.0.0"}],
  resource_domains: [MyResources.Domain]
}
```

The finance package is a dependency of every proxy build already (listed in
`config/plugin_packages.exs`, from Hex, or from a checkout of
alternera-finance when `ALTERNERA_FINANCE_PATH` names one, an absolute
path), so it needs only `resource_domains: [Alternera.Resources.Finance]`.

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
