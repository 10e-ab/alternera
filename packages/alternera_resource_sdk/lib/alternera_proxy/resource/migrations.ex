defmodule AlterneraProxy.Resource.Migrations do
  @moduledoc """
  Runs a resource package's migrations into its own Postgres schema.

  The schema is created first, and `Ecto.Migrator` runs with that schema as
  its prefix, so the package's `schema_migrations` table lives inside it.
  Dropping an orphaned package's schema therefore drops its migration record
  too, and a package added back later migrates from scratch.

  The proxy's `AlterneraProxy.Resources.Migrator` and the package test kit
  (`AlterneraProxy.Resource.Test`) both run packages through here.
  """

  require Logger

  alias AlterneraProxy.Resource.Repo

  @doc ~s|The package's Postgres schema, `"resources_<package id>"`.|
  @spec schema(module()) :: String.t()
  def schema(domain), do: "resources_#{domain.__resource_package__().id}"

  @doc """
  Runs every pending migration under `path` for the package of `domain` on
  `AlterneraProxy.Resource.Repo`, which must be started (or, in the proxy's
  tests, routed to a started repo). Returns the versions it ran. Extra
  `opts` go to `Ecto.Migrator.run/4`.
  """
  @spec migrate(module(), Path.t(), keyword()) :: [integer()]
  def migrate(domain, path, opts \\ []) do
    schema = schema(domain)

    unless AlterneraProxy.Resource.valid_id?(domain.__resource_package__().id) do
      raise ArgumentError, "#{inspect(domain)}: invalid package id"
    end

    unless File.dir?(path) do
      Logger.error("Resource package #{inspect(domain)}: no migrations directory at #{path}")
      raise ArgumentError, "#{inspect(domain)}: no migrations directory at #{path}"
    end

    # The id is validated above, so the quoted name holds only [a-z0-9_].
    Repo.query!(~s|CREATE SCHEMA IF NOT EXISTS "#{schema}"|, [], log: false)

    Ecto.Migrator.run(Repo, path, :up, Keyword.merge([all: true, prefix: schema], opts))
  end
end
