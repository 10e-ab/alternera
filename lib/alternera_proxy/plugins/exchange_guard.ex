defmodule AlterneraProxy.Plugins.ExchangeGuard do
  @moduledoc """
  What the Throttle and Circuit breaker steps share (`Plugins.Throttle`,
  `Plugins.CircuitBreaker`): a guard (`Pipelines.Guards`) that a step in
  Before enters for the rest of the exchange, and that its Close in After
  (`Plugins.Close`) leaves.

  The step's settings are a container's (`Guards.setting_keys/1`), and
  `on_refusal`: `"fail"` (the default) raises `throttled` or
  `circuit_open`; `"skip_to_after"` answers with that error's answer (429
  or 503, `Retry-After`) and skips to After below its Close
  (`{:skip_to_after, …}`, `Pipelines.Runner`). Its
  turn belongs to the exchange, so the process that holds it is the
  door's (`Hold.owner/1`, the request's `pipeline_owner`), not the task
  the step runs in; `{:hold, passes, summary}` asks the runner to keep the
  passes until the Close, which gives them back through `release/3`
  (`Plugin.Provisional.Hold`). A dry run or a pipeline test takes no turn:
  its traffic is not the partner's. A preview of an exchange the step
  refused refuses it again (`Hold.recorded_refusal/1`), so the preview
  shows what the exchange went through.
  """

  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Plugin.Provisional.Hold

  @on_refusal ~w(fail skip_to_after)

  @doc "What a refused exchange does: fail, or skip to After."
  @spec on_refusal_values() :: [String.t()]
  def on_refusal_values, do: @on_refusal

  @doc "Checks a step's settings; the opts keep them with the kind."
  @spec init(Guards.kind(), term()) :: {:ok, map()} | {:error, [String.t()]}
  def init(kind, settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    {on_refusal, settings} = Map.pop(settings, "on_refusal", "fail")
    known = Guards.setting_keys(kind)

    case Map.keys(settings) -- known do
      [] ->
        case Guards.setting_errors(kind, settings) ++ on_refusal_errors(on_refusal) do
          [] ->
            {:ok,
             %{
               kind: kind,
               name: Map.get(settings, "name"),
               settings: Guards.settings(kind, settings),
               on_refusal: on_refusal
             }}

          errors ->
            {:error, errors}
        end

      unknown ->
        {:error, ["unknown setting(s): #{unknown |> Enum.sort() |> Enum.join(", ")}"]}
    end
  end

  def init(_kind, _settings), do: {:error, ["settings must be an object"]}

  defp on_refusal_errors(value) when value in @on_refusal, do: []

  defp on_refusal_errors(_value),
    do: ["on_refusal is #{Enum.map_join(@on_refusal, " or ", &inspect/1)}"]

  @doc "What a step raises: its refusal, unless it skips to After on one."
  @spec raises(Guards.kind(), term()) :: [String.t()]
  def raises(kind, %{"on_refusal" => "skip_to_after"}) when kind in [:throttle, :circuit_breaker],
    do: []

  def raises(:throttle, _settings), do: ["throttled"]
  def raises(:circuit_breaker, _settings), do: ["circuit_open"]

  @doc "Enters the step's guard, waiting at most the time the pipeline has left."
  @spec request(map(), map()) ::
          {:hold, list(), map()}
          | {:error, String.t(), String.t(), map()}
          | {:skip_to_after, String.t(), String.t(), map()}
  def request(opts, context) do
    case {Map.get(context, :dry_run?) == true, Hold.recorded_refusal(context)} do
      {true, %{"type" => type} = refusal} ->
        message = Map.get(refusal, "message") || "#{type} when the exchange was recorded"
        refused(opts, type, message, Map.get(refusal, "retry_after_ms"))

      {true, _none} ->
        hold([])

      {false, _none} ->
        if Hold.test_run?(context), do: hold([]), else: enter(opts, context)
    end
  end

  defp enter(opts, context) do
    guard = %{
      kind: opts.kind,
      tenant_id: Map.get(context, :tenant_id),
      name: opts.name || "#{Map.get(context, :pipeline_id)}/#{Map.get(context, :step)}",
      settings: opts.settings
    }

    owner = Hold.owner(context)

    case Guards.enter([guard], Map.get(context, :time_left_ms, 10_000), owner: owner, hold?: true) do
      {:ok, passes} -> hold(passes)
      {:error, type, message, retry_in_ms} -> refused(opts, type, message, retry_in_ms)
    end
  end

  defp hold(passes), do: {:hold, passes, %{held: length(passes)}}

  @doc """
  Gives the passes back (`c:AlterneraProxy.Plugin.Provisional.Hold.release/3`):
  a throttle frees its turn, a breaker counts the outcome, once.
  """
  @spec release(list(), Hold.outcome(), map()) :: :ok
  def release(passes, outcome, _context), do: Guards.leave(passes, outcome)

  defp refused(%{on_refusal: "skip_to_after"}, type, message, retry_in_ms),
    do: {:skip_to_after, type, message, Guards.refusal(type, retry_in_ms)}

  defp refused(_opts, type, message, retry_in_ms),
    do: {:error, type, message, Guards.refusal(type, retry_in_ms)}
end
