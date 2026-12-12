defmodule Alternera.Editing.EndedDrafts do
  @moduledoc """
  How the draft of a new pipeline ended, by its session's key: created or
  discarded. A `new:` draft's row goes when it ends, and an idle session's
  goes the same way (`Editing.Session`), so without this a participant still
  holding the key could not tell a draft that was finished from one that
  timed out, and would open the first as a blank draft under the same id,
  whose Create makes a second pipeline. `Editing.Sessions.open/2` refuses
  such a key with `{:error, {:draft_ended, info}}`.

  `info` is `%{outcome: {:created, id} | :discarded, by: name, participant_id: id}`.

  An entry lives in this instance's memory for at least `@ttl_ms`, as long
  as a Workbench tab plausibly stays hidden, and no longer than the
  instance: a key is random and nothing else ever asks for it. A participant on
  another instance, whose session of the key runs apart from this one, is
  not told.
  """

  use GenServer

  require Logger

  @table __MODULE__
  @ttl_ms :timer.hours(24)
  @sweep_ms :timer.hours(1)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Records how the draft of `key` ended."
  @spec put(term(), map()) :: :ok
  def put(key, info) do
    :ets.insert(@table, {key, info, now_ms()})
    :ok
  rescue
    # This table restarting must not fail the save that just went through.
    error in ArgumentError ->
      Logger.error("Ended draft #{inspect(key)} not recorded: #{Exception.message(error)}")
      :ok
  end

  @doc "How the draft of `key` ended, or `:error` when it has not."
  @spec fetch(term()) :: {:ok, map()} | :error
  def fetch(key) do
    case :ets.lookup(@table, key) do
      [{^key, info, _at}] -> {:ok, info}
      [] -> :error
    end
  rescue
    error in ArgumentError ->
      Logger.error("Ended draft #{inspect(key)} not read: #{Exception.message(error)}")
      :error
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    oldest = now_ms() - @ttl_ms
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", oldest}], [true]}])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
