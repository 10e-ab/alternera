defmodule AlterneraProxy.Resources.TenantSweeper do
  @moduledoc """
  Removes resource records whose tenant no longer exists (spec 069, FR-009):
  daily from the Oban crontab (`config/runtime.exs`) and once at boot
  (`AlterneraProxy.Application`). A no-op when no resource package is
  registered.

  A tenant's destroy deletes its records itself
  (`AlterneraProxy.Resources.TenantCleanup`), but that can fail, or run while
  the resource database is down, and a backup of one database can be
  restored without the other. The sweep catches all three. It reads the
  tenant ids the resource tables hold first and asks the main repo which of
  those still exist second, so a tenant created during the sweep is never in
  the missing set: its records were made after it existed. Each run logs what
  it removed.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: 3_600]

  require Logger

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Resource.Repo, as: ResourceRepo
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxy.Resources.TenantCleanup

  @impl Oban.Worker
  def perform(_job) do
    case sweep() do
      {:ok, _removed} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Sweeps once. Returns `{:ok, %{"<schema>.<table>" => rows}}` with the tables
  it removed rows from, or `{:error, reason}`, logged. Without a running
  resource repo (no `:resources` in the licence at boot) there is nothing to
  sweep: `{:ok, %{}}`, logged at info.
  """
  @spec sweep([Registry.entry()]) :: {:ok, %{String.t() => pos_integer()}} | {:error, term()}
  def sweep(entries \\ Registry.all()) do
    case {TenantCleanup.tables(entries), TenantCleanup.repo_running?()} do
      {[], _} ->
        {:ok, %{}}

      {_tables, false} ->
        Logger.info("Resource repo not running; resource sweep skipped")
        {:ok, %{}}

      {tables, true} ->
        sweep_tables(tables)
    end
  end

  defp sweep_tables(tables) do
    held = held_tenants(tables)
    missing = held -- existing_tenants(held)

    if missing == [] do
      {:ok, %{}}
    else
      removed = delete_missing(tables, Enum.map(missing, &Ecto.UUID.dump!/1))

      Logger.warning(
        "Resource sweep removed the records of #{length(missing)} deleted tenant(s) " <>
          "#{inspect(missing)}: #{inspect(removed)}"
      )

      {:ok, removed}
    end
  rescue
    error ->
      Logger.error("Resource sweep failed: #{Exception.message(error)}")
      {:error, error}
  end

  defp held_tenants(tables) do
    union =
      Enum.map_join(tables, " UNION ", fn t ->
        "SELECT DISTINCT tenant_id FROM #{TenantCleanup.quoted(t)}"
      end)

    %{rows: rows} = ResourceRepo.query!(union)
    Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  defp existing_tenants([]), do: []

  defp existing_tenants(ids) do
    %{rows: rows} =
      Repo.query!("SELECT id FROM tenants WHERE id = ANY($1)", [Enum.map(ids, &Ecto.UUID.dump!/1)])

    Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  defp delete_missing(tables, missing) do
    {:ok, removed} =
      ResourceRepo.transaction(fn ->
        for {schema, table} = t <- tables,
            %{num_rows: rows} =
              ResourceRepo.query!(
                "DELETE FROM #{TenantCleanup.quoted(t)} WHERE tenant_id = ANY($1)",
                [missing]
              ),
            rows > 0,
            into: %{},
            do: {"#{schema}.#{table}", rows}
      end)

    removed
  end
end
