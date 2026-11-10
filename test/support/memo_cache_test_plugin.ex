defmodule AlterneraProxy.MemoCacheTestPlugin do
  @moduledoc """
  A response cache written on the SDK alone, for the tests of holding
  steps (`Plugin.CallAdapter`): no runner support of its own, no
  `Provisional` module. `call/3` resolves its `key` template
  and looks it up in an ETS table the test owns (`table`, an existing
  atom's name); a hit answers there and After runs from below its Close,
  a miss runs on. At its Close, `leave/3` keeps a 200 by asking to see its
  body as it leaves (`{:observe_body, …}`), and this module is that
  observer too: `chunk/2` gathers the body, `finish/2` stores it,
  `abort/2` forgets it. A preview reads and never writes
  (`previews: :enter`). It is not installed; a test prepares a Throttle step
  and puts this module and its opts in its place.
  """

  use AlterneraProxy.Plugin,
    id: "memo_cache_test",
    name: "Memo cache test",
    description: "A response cache on the SDK alone, for the SDK's tests.",
    feature: nil,
    previews: :enter

  alias AlterneraProxy.Plugin.Inputs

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
    key = Inputs.resolve(inputs, opts.key)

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

  @impl true
  def leave({:fill, table, key}, {:response, 200, headers}, _context) do
    headers = Enum.to_list(headers)

    {:observe_body, {__MODULE__, %{table: table, key: key, headers: headers, body: []}},
     %{memo: "keeping"}}
  end

  def leave(_state, _outcome, _context), do: {:ok, %{memo: "not kept"}}

  @impl true
  def describe(_settings), do: "Memo cache"

  @impl true
  def editor, do: nil

  @doc false
  def chunk(bytes, state), do: {:ok, %{state | body: [state.body, bytes]}}

  @doc false
  def finish(_trailers, state) do
    body = IO.iodata_to_binary(state.body)
    :ets.insert(state.table, {state.key, %{status: 200, headers: state.headers, body: body}})
    :ok
  end

  @doc false
  def abort(_reason, _state), do: :ok
end
