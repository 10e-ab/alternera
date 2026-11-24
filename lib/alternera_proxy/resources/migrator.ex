defmodule AlterneraProxy.Resources.Migrator do
  @moduledoc """
  Runs the migrations of every registered resource package, after the
  proxy's own (spec 069, research R15): `Release.migrate/0` in a release,
  `mix alternera.resources.migrate` (part of the `ecto.migrate` alias) in
  development and tests.

  Packages run in the order `:resource_domains` lists them, each into its
  own schema with its own `schema_migrations` (`AlterneraProxy.Resource.Migrations`).
  A package's migrations are the `priv/resource_repo/migrations` of its OTP
  application. A package that left the build keeps its schema: nothing here
  drops one (FR-016).
  """

  require Logger

  alias AlterneraProxy.Resource.Migrations
  alias AlterneraProxy.Resources.Registry

  @doc """
  Migrates every registered package on `AlterneraProxy.Resource.Repo`, which
  must be running (or routed to a running repo). Returns
  `[{domain, versions_run}]`. `opts` go to `Ecto.Migrator.run/4`.
  """
  @spec migrate_all(keyword()) :: [{module(), [integer()]}]
  def migrate_all(opts \\ []) do
    for domain <- Registry.domains() do
      {domain, Migrations.migrate(domain, migrations_path(domain), opts)}
    end
  end

  @doc """
  The migrations directory of the package `domain` belongs to. Found from
  the domain's compiled module, so it works in a release and under Mix
  without the package's application being loaded.
  """
  @spec migrations_path(module()) :: Path.t()
  def migrations_path(domain) do
    case :code.which(domain) do
      path when is_list(path) ->
        path
        |> to_string()
        |> Path.dirname()
        |> Path.dirname()
        |> Path.join("priv/resource_repo/migrations")

      other ->
        Logger.error(
          "Resource package #{inspect(domain)}: no compiled module (#{inspect(other)})"
        )

        raise ArgumentError, "#{inspect(domain)} is not loaded"
    end
  end
end
