defmodule AlterneraProxy.Resource.Test do
  @moduledoc """
  The database side of a resource package's own tests, with no proxy around.

  In `test/test_helper.exs`:

      AlterneraProxy.Resource.Test.start_database!(Finance.Resources)
      ExUnit.start()

  `start_database!/2` creates the test database when it is missing, starts
  `AlterneraProxy.Resource.Repo` on it, runs the package's migrations and
  puts the repo's sandbox in manual mode. Configure
  the repo in the package's `config/test.exs`:

      config :alternera_resource_sdk, AlterneraProxy.Resource.Repo,
        database: "finance_test",
        pool: Ecto.Adapters.SQL.Sandbox,
        priv: "priv/resource_repo"

  The contract kit (`AlterneraProxy.Resource.Test.Contract`) and tests of
  the package's own check out the sandbox with `checkout/1` and make tenant
  ids with `create_tenant!/0`.
  """

  require Logger

  alias AlterneraProxy.Resource.Migrations
  alias AlterneraProxy.Resource.Repo
  alias Ecto.Adapters.Postgres
  alias Ecto.Adapters.SQL.Sandbox

  @doc """
  Prepares the test database for the package of `domain`. `:priv` is the
  directory that holds the package's `migrations` (default
  `"priv/resource_repo"`, relative to the package project).
  """
  @spec start_database!(module(), keyword()) :: :ok
  def start_database!(domain, opts \\ []) do
    priv = Keyword.get(opts, :priv, "priv/resource_repo")
    config = Repo.config()

    case Postgres.storage_up(config) do
      :ok ->
        :ok

      {:error, :already_up} ->
        :ok

      {:error, reason} ->
        Logger.error("Could not create the resource test database: #{inspect(reason)}")
        raise "could not create the resource test database: #{inspect(reason)}"
    end

    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    case Repo.start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    Migrations.migrate(domain, Path.join(priv, "migrations"), log: false)

    Sandbox.mode(Repo, :manual)
  end

  @doc "Checks out a sandbox connection for the test; shared unless the test is async."
  @spec checkout(map()) :: :ok
  def checkout(context \\ %{}) do
    pid = Sandbox.start_owner!(Repo, shared: not Map.get(context, :async, false))
    ExUnit.Callbacks.on_exit(fn -> Sandbox.stop_owner(pid) end)
    :ok
  end

  @doc """
  A stand-in tenant id. Resource tables have no foreign key to a tenants
  table, so a tenant is only an id here.
  """
  @spec create_tenant!() :: String.t()
  def create_tenant!, do: Ecto.UUID.generate()
end
