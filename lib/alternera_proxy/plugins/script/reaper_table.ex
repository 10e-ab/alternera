defmodule AlterneraProxy.Plugins.Script.ReaperTable do
  @moduledoc """
  Owns the table of Script calls in flight that `Script.Reaper` watches, a
  row `{worker, caller, deadline_ms}` per call, written by the process that
  starts the call. It does nothing else, so it outlives a `Reaper` that
  crashes, and the restarted `Reaper` takes the calls back from the table.
  """

  use GenServer

  @table :script_reaper_calls

  @doc "The table's default name."
  @spec table() :: atom()
  def table, do: @table

  def start_link(opts \\ []) do
    table = Keyword.get(opts, :table, @table)
    GenServer.start_link(__MODULE__, table, name: Keyword.get(opts, :name, table))
  end

  @impl true
  def init(table) do
    _ = :ets.new(table, [:named_table, :public, :set, write_concurrency: true])
    {:ok, table}
  end
end
