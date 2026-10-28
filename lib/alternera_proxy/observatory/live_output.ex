defmodule AlterneraProxy.Observatory.LiveOutput do
  @moduledoc """
  ETS + PubSub helper for streaming test output in real time.

  Accumulates output per run in an ETS table so late-joining viewers
  can catch up, and broadcasts chunks via PubSub for live streaming.

  Single writer per run (TestWorker), multiple readers (LiveViews).

  ETS stores `{run_id, chunks_iodata, total_bytes}` tuples. Chunks are stored
  as a reversed iodata list and only joined on read via `get_output/1`.
  """

  require Logger

  @table :observatory_live_output
  @pubsub AlterneraProxy.PubSub
  # Stop accumulating in ETS beyond this size. Matches the raw_output cap in
  # TestWorker. PubSub chunks are still broadcast regardless so live viewers
  # see everything; a viewer who opens the page later catches up from ETS
  # only, so the cap must hold a whole run: the system suite's log is about
  # 1.1 MB at 3,000 tests (2026-10) and was cut off halfway at 500 KB.
  @max_ets_bytes 2_000_000

  @doc """
  Creates the ETS table. Called from application.ex at startup.
  Safe to call multiple times (idempotent).
  """
  def init do
    if :ets.whereis(@table) == :undefined do
      try do
        :ets.new(@table, [:named_table, :public, :set])
      catch
        :error, :badarg -> :ok
      end
    end

    :ok
  end

  @doc """
  Initializes a new streaming session for a run.
  """
  def start_run(run_id) do
    ensure_table()
    :ets.insert(@table, {run_id, [], 0})
  end

  @doc """
  Appends a chunk of output for a run and broadcasts it via PubSub.
  """
  def append_output(run_id, chunk) do
    ensure_table()

    # Append to accumulated output in ETS, but stop growing past @max_ets_bytes.
    # PubSub broadcast always happens so live viewers still see all output.
    chunk_size = byte_size(chunk)

    case :ets.lookup(@table, run_id) do
      [{^run_id, chunks, total}]
      when is_list(chunks) and total + chunk_size <= @max_ets_bytes ->
        :ets.insert(@table, {run_id, [chunk | chunks], total + chunk_size})

      [{^run_id, _chunks, _total}] ->
        # Already at cap — skip ETS update, just broadcast
        :ok

      [{^run_id, _legacy}] ->
        # Legacy/unexpected 2-element tuple — reinitialize with proper format
        Logger.warning(
          "Observatory LiveOutput: reinitializing unexpected ETS format for run #{run_id}"
        )

        :ets.insert(@table, {run_id, [chunk], chunk_size})

      [] ->
        :ets.insert(@table, {run_id, [chunk], chunk_size})
    end

    Phoenix.PubSub.broadcast(@pubsub, output_topic(run_id), {:output_chunk, run_id, chunk})
  end

  @doc """
  Marks output streaming as complete and schedules ETS cleanup.
  """
  def finish_run(run_id) do
    Phoenix.PubSub.broadcast(@pubsub, output_topic(run_id), {:output_complete, run_id})

    if table_exists?() do
      # Mark the entry as finished (replace chunks with the final binary) so
      # late-joining LiveViews can still catch up during the cleanup window.
      # Using a binary sentinel lets streaming?/1 still return true (entry exists)
      # while signalling that no more chunks will arrive.
      final_output = get_output(run_id)
      :ets.insert(@table, {run_id, :finished, final_output})
      :timer.apply_after(15_000, __MODULE__, :safe_delete, [run_id])
    end
  end

  @doc false
  def safe_delete(run_id) do
    if table_exists?(), do: :ets.delete(@table, run_id)
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Reads accumulated output from ETS for catch-up on late join.
  Returns empty string if no entry exists or table not ready.
  """
  def get_output(run_id) do
    if table_exists?() do
      case :ets.lookup(@table, run_id) do
        [{^run_id, chunks, _total}] when is_list(chunks) ->
          chunks |> Enum.reverse() |> IO.iodata_to_binary()

        [{^run_id, :finished, output}] when is_binary(output) ->
          output

        [{^run_id, output}] when is_binary(output) ->
          output

        _other ->
          ""
      end
    else
      ""
    end
  end

  @doc """
  Subscribes to live output PubSub, then reads accumulated output from ETS.

  Subscribing first ensures no chunks are silently lost: any chunk arriving
  after the subscribe is guaranteed to be delivered via PubSub. A chunk that
  arrives in the narrow window between the subscribe and the ETS read may
  appear in both the catch-up data and the PubSub stream (transient duplicate),
  which is the acceptable trade-off versus silently dropping messages.
  """
  def subscribe_and_get(run_id) do
    topic = output_topic(run_id)
    Phoenix.PubSub.subscribe(@pubsub, topic)
    get_output(run_id)
  end

  @doc """
  Returns true if a run is currently streaming output.
  """
  def streaming?(run_id) do
    table_exists?() and :ets.member(@table, run_id)
  end

  @doc """
  Returns the PubSub topic for a run's output stream.
  """
  def output_topic(run_id) do
    "observatory:run:#{run_id}:output"
  end

  defp table_exists? do
    :ets.whereis(@table) != :undefined
  end

  defp ensure_table do
    unless table_exists?() do
      init()
    end
  end
end
