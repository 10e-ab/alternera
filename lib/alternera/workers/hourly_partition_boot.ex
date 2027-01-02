defmodule Alternera.Workers.HourlyPartitionBoot do
  @moduledoc """
  Creates the partitions ahead of every hourly tenant when the node starts,
  before the listeners do.

  Hours are created two days ahead, where days, weeks and months are four
  weeks ahead or more. A system that was down longer has no partition for the
  current hour, and `PartitionMaintenanceWorker` runs up to three hours after
  the start. Rows written until then would go to the tenant's default
  partition, which retention never touches, and while they are there the
  partition of their hour cannot be created.

  Runs in `init/1`, so the supervisor waits for it, and returns `:ignore`: no
  process is left. After an ordinary restart it creates nothing, and with no
  hourly tenant it is one query. A failure is logged and never stops the
  start. Not run under the SQL sandbox, where it would write outside the
  tests' transactions.
  """

  use GenServer, restart: :temporary

  import Ecto.Query

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Licensing
  alias Alternera.Repo
  alias Alternera.Workers.PartitionMaintenanceWorker

  @spec start_link(term()) :: :ignore
  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok)

  @impl true
  def init(:ok) do
    # A node that starts without the database does it when that is back.
    unless sandbox?() or not Repo.waits_for_connection?(), do: run()
    :ignore
  end

  @doc "Creates what is missing for every enabled hourly tenant."
  @spec run() :: :ok
  def run do
    if Licensing.feature_enabled?(:advanced_retention) do
      Tenant
      |> where([t], t.partition_interval == :hour and t.disabled == false)
      |> select([t], t.id)
      |> Repo.all()
      # Logs what it could not create.
      |> Enum.each(&PartitionMaintenanceWorker.maintain_tenant/1)
    end

    :ok
  rescue
    error ->
      Logger.error(
        "Could not create the hour partitions at start; the next partition maintenance " <>
          "will: #{Exception.message(error)}"
      )

      :ok
  end

  defp sandbox? do
    :alternera |> Application.get_env(Repo, []) |> Keyword.get(:pool) == Ecto.Adapters.SQL.Sandbox
  end
end
