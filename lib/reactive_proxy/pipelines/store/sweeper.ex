defmodule ReactiveProxy.Pipelines.Store.Sweeper do
  @moduledoc """
  Housekeeping of the pipeline store (spec 062, research R2, R9).

    * Every #{10} seconds it finds the rows whose lifetime has passed and
      has their tenant's `Store.Writer` remove them (a read already treats
      them as absent; the sweep frees their memory and their counters).
    * When it starts it removes every `tenants/*/cache` directory under
      the body storage root: the bodies cached responses spilled to disk
      by an earlier run of the proxy, whose entries died with it (D1).
  """

  use GenServer

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Pipelines.Store
  alias ReactiveProxy.Pipelines.Store.Table

  @interval_ms 10_000
  @batch 1_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Runs a sweep now and waits for it (tests, and the stores view's refresh)."
  @spec sweep_now() :: :ok
  def sweep_now, do: GenServer.call(__MODULE__, :sweep, 30_000)

  @impl true
  def init(opts) do
    if Keyword.get(opts, :wipe_spill_dirs, true), do: wipe_spill_dirs()
    schedule()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:sweep, _from, state) do
    sweep()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule()
    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :sweep, @interval_ms)

  defp sweep do
    now_ms = System.monotonic_time(:millisecond)
    spec = [{{:"$1", :_, :_, :_, :"$2", :_}, [{:<, :"$2", now_ms}], [:"$1"]}]

    Table.entries()
    |> :ets.select(spec)
    |> Enum.group_by(fn {tenant, _ref, _key} -> tenant end)
    |> Enum.each(fn {tenant, keys} ->
      keys
      |> Enum.chunk_every(@batch)
      |> Enum.each(fn batch ->
        case Store.expire(tenant, batch, now_ms) do
          {:ok, _count} ->
            :ok

          {:error, reason} ->
            Logger.error("Pipeline store sweep of tenant #{tenant} failed: #{inspect(reason)}")
        end
      end)
    end)
  end

  defp wipe_spill_dirs do
    root = BodyStorage.storage_root()

    for dir <- Path.wildcard(Path.join([root, "tenants", "*", "cache"])) do
      case File.rm_rf(dir) do
        {:ok, _removed} ->
          :ok

        {:error, reason, file} ->
          Logger.error(
            "Pipeline store: could not remove the cached bodies at #{file}: #{inspect(reason)}"
          )
      end
    end

    :ok
  end
end
