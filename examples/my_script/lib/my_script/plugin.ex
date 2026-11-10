defmodule MyScript.Plugin do
  @moduledoc """
  A step that runs a small script on a message's body. The language is in Gleam
  (`core/src/my_script_core.gleam`); this module is the names the contract asks
  for, and the two instructions that need the proxy: `count` writes a store and
  `call` runs a pipeline.
  """

  use AlterneraProxy.Plugin,
    sdk: 1,
    id: "my_script",
    name: "My Script",
    description: "Runs a small script on the body.",
    directional: true,
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis

  alias AlterneraProxy.Plugin.Provisional.Calls
  alias AlterneraProxy.Plugin.Provisional.Store

  @impl AlterneraProxy.Plugin
  def init(%{"direction" => direction} = settings) when direction in ["request", "response"] do
    case :my_script_core.parse(Map.get(settings, "source", "")) do
      {:ok, ops} -> {:ok, %{direction: String.to_existing_atom(direction), ops: ops}}
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["direction must be request or response"]}

  @impl AlterneraProxy.Plugin
  def requirements(%{direction: :request}), do: [:request_body]
  def requirements(%{direction: :response}), do: [:response_body]

  @impl AlterneraProxy.Plugin
  def side_effect?, do: true

  @impl AlterneraProxy.Plugin
  def request_body(body, opts, context), do: run(body, opts, context)

  @impl AlterneraProxy.Plugin
  def response_body(body, opts, context), do: run(body, opts, context)

  @impl AlterneraProxy.Plugin
  def editor, do: MyScript.Editor

  @impl AlterneraProxy.Plugin
  def describe(settings) do
    case ops(settings) do
      [] -> "Runs nothing"
      [_op] -> "Runs 1 instruction"
      ops -> "Runs #{length(ops)} instructions"
    end
  end

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def step_reads(%{"direction" => "request"}), do: %{fields: ["req.body"], unknown: false}
  def step_reads(%{"direction" => "response"}), do: %{fields: ["res.body"], unknown: false}
  def step_reads(_settings), do: nil

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def pipelines_called(settings), do: settings |> ops() |> :my_script_core.pipelines()

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def stores(settings), do: {[], settings |> ops() |> :my_script_core.stores()}

  defp ops(settings) do
    case :my_script_core.parse(Map.get(settings, "source", "")) do
      {:ok, ops} -> ops
      {:error, _message} -> []
    end
  end

  defp run(body, %{ops: ops}, context) do
    started = %{body: body, calls: Calls.start(context), counted: 0, called: 0}

    case Enum.reduce_while(ops, started, &instruction(&1, &2, context)) do
      {:failed, type, message} -> {:error, type, message}
      done -> finish(done, length(ops))
    end
  end

  defp finish(%{body: body, counted: counted, called: called, calls: calls}, ran) do
    summary = %{ran: ran, counted: counted, called: called}

    case calls do
      nil -> {:ok, body, summary}
      handle -> {:ok, body, summary, Calls.finish(%{}, handle)}
    end
  end

  # A pipeline test run scopes its writes with `:store_tenant`, and writes them
  # for real to that private store.
  defp instruction({:count, store, key}, state, context) do
    scoped = context[:store_tenant]
    dry_run? = context[:dry_run?] == true and is_nil(scoped)
    options = [create_if_missing: true, initial: 0, dry_run?: dry_run?]

    case Store.update(scoped || context.tenant_id, store, key, {:increment, 1}, options) do
      {:ok, _value, _created} -> {:cont, %{state | counted: state.counted + 1}}
      {:error, why} -> {:halt, {:failed, :store_failed, "count #{store}: #{why}"}}
    end
  end

  # No handle in a test or a preview: nothing to call, so the script goes on.
  defp instruction({:call, _pipeline}, %{calls: nil} = state, _context), do: {:cont, state}

  # A call runs on the exchange as the step got it, not on this script's edits
  # so far, and the script goes on from the body the call left.
  defp instruction({:call, pipeline}, state, context) do
    case Calls.call(state.calls, {pipeline, %{}}, context.time_left_ms) do
      {{:ok, %{current: body}}, calls} ->
        {:cont, %{state | body: body, calls: calls, called: state.called + 1}}

      {{:error, type, message}, _calls} ->
        {:halt, {:failed, type, message}}
    end
  end

  defp instruction(op, state, _context) do
    {:cont, %{state | body: :my_script_core.apply_op(op, state.body)}}
  end
end
