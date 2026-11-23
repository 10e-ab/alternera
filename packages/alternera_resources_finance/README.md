# alternera_resources_finance

The first-party reference resource package, built on `alternera_resource_sdk`.
It holds finance reference data: Currency, Unit of measure and VAT code.

It is opt-in: list `AlterneraProxy.Resources.Finance` under `:resource_domains`
in `config/plugins.exs` to build it into the proxy. Its tables live in the
Postgres schema `resources_finance`.

Run its contract tests with `mix test` in this directory.
