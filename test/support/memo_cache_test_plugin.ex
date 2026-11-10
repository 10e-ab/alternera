defmodule AlterneraProxy.MemoCacheTestPlugin do
  @moduledoc """
  A response cache written on the SDK alone, for the tests of holding
  steps (`Plugin.CallAdapter`): no runner support of its own, no
  `Provisional` module. `call/3` resolves its `key` template
  and looks it up in an ETS table the test owns (`table`, an existing
  atom's name); a hit answers there and After runs from below its Close,
  a miss runs on. At its Close, `leave/3` keeps a 200 by asking to see its
  body as it leaves (`{:observe_body, …}`), unless the response says
  `Cache-Control: no-store`, which it reads through the Close's inputs (a
  read its `signature/2` adds). This module is that observer too
  (`Plugin.BodyObserver`): `open/2` keeps the door's head, `chunk/2`
  gathers the body, `finish/2` stores it, `abort/2` forgets it and
  counts the abort in the table under `:aborts`. A preview reads and never writes
  (`previews: :enter`). It is not installed; a test prepares a Throttle step
  and puts this module and its opts in its place.
  """

  use AlterneraProxy.Plugin,
    id: "memo_cache_test",
    name: "Memo cache test",
    description: "A response cache on the SDK alone, for the SDK's tests.",
    feature: nil,
    previews: :enter

  @behaviour AlterneraProxy.Plugin.BodyObserver

  alias AlterneraProxy.Plugin.Inputs

  @no_store %{in: :response_headers, name: "cache-control"}

  @impl true
  def settings_schema do
    [
      %{
        key: "key",
        type: :string,
        role: :template,
        description: "The lookup key.",
        required: true
      },
      %{key: "table", type: :string, description: "The ETS table's name.", required: true}
    ]
  end

  @impl true
  def init(%{"key" => key, "table" => table}) when is_binary(key) and is_binary(table),
    do: {:ok, %{key: key, table: String.to_existing_atom(table)}}

  def init(_settings), do: {:error, ["key and table are required"]}

  @impl true
  def call(inputs, opts, context) do
    key = Inputs.resolve(inputs, ["key"])

    case :ets.lookup(opts.table, key) do
      [{^key, %{status: status, headers: headers, body: body}}] ->
        {:respond, %{status: status, headers: [{"x-memo", "hit"} | headers], body: body}, [],
         %{memo: "hit"}}

      [] when context.dry_run? == true ->
        {:hold, :preview, %{memo: "miss", writes: false}}

      [] ->
        {:hold, {:fill, opts.table, key}, %{memo: "miss"}}
    end
  end

  @impl AlterneraProxy.Plugin
  def signature(_settings, derived),
    do: %{derived | reads: derived.reads ++ [%{location: @no_store, at: []}]}

  @impl true
  def leave({:fill, table, key}, {:response, 200, headers}, context) do
    case Inputs.read(context.inputs, @no_store) do
      {:ok, "no-store"} ->
        {:ok, %{memo: "not kept", reason: "no-store"}}

      _keep ->
        state = %{table: table, key: key, headers: Enum.to_list(headers), body: []}
        {:observe_body, {__MODULE__, state}, %{memo: "keeping"}}
    end
  end

  def leave(_state, _outcome, _context), do: {:ok, %{memo: "not kept"}}

  @impl true
  def describe(_settings), do: "Memo cache"

  @impl true
  def editor, do: nil

  @impl AlterneraProxy.Plugin.BodyObserver
  def open(head, state), do: {:ok, %{state | headers: head.headers}}

  @impl AlterneraProxy.Plugin.BodyObserver
  def chunk(bytes, state), do: {:ok, %{state | body: [state.body, bytes]}}

  @impl AlterneraProxy.Plugin.BodyObserver
  def finish(_trailers, state) do
    body = IO.iodata_to_binary(state.body)
    :ets.insert(state.table, {state.key, %{status: 200, headers: state.headers, body: body}})
    :ok
  end

  @impl AlterneraProxy.Plugin.BodyObserver
  def abort(_reason, state) do
    :ets.update_counter(state.table, :aborts, 1, {:aborts, 0})
    :ok
  end
end
