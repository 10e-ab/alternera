defmodule AlterneraProxy.Plugins.Throttle do
  @moduledoc """
  Throttles the rest of the exchange: in Before, the step waits for a
  turn of the named throttle (`Plugins.Throttle.Gate`) and holds it until its
  Close in After gives it back (`Plugins.Close`), so the steps after it
  in Before, the Implementation and the After steps above the Close run
  inside the turn.

      %{"id" => "erp-turn", "plugin" => "throttle",
        "settings" => %{"name" => "erp", "calls" => 10, "per_ms" => 5000}}

  The settings are a Throttle container's (`calls` per `per_ms`,
  `max_concurrent`, `max_wait_ms`, `name`); the container throttles the
  outbound calls of the steps inside it instead. No turn in time fails
  the step `throttled` (429), which a Try or On error takes. It stands in
  Before only, with its Close in After (`exchange_opener/0`).

  `on_refusal`, the step's own setting: `"fail"` (the default) raises
  `throttled`; `"skip_to_after"` answers with that error's answer (429,
  `Retry-After`) and skips to After below its Close (`{:skip_to_after, …}`,
  `Pipelines.Runner`). `{:hold, passes, summary}` asks the runner to keep
  the pass until the Close, which gives it back through `release/3`
  (`Plugin.Provisional.Hold`). What it shares with the other guard step
  is written out in each package, by decision, so neither depends on the
  other.
  """

  use AlterneraProxy.Plugin,
    id: "throttle",
    name: "Throttle",
    description:
      "Throttles the rest of the exchange: waits for a turn here and holds it until its Close in After. Before only.",
    feature: nil,
    docs: "../../../docs/throttle.md",
    guide: "../../../docs/guide.md",
    recipes: "../../../docs/recipes.md"

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing
  @behaviour AlterneraProxy.Plugin.Provisional.Hold

  alias AlterneraProxy.Plugin.Provisional.Hold
  alias AlterneraProxy.Plugins.Throttle.Gate

  @on_refusal ~w(fail skip_to_after)

  @impl true
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    {on_refusal, settings} = Map.pop(settings, "on_refusal", "fail")

    case Map.keys(settings) -- Gate.setting_keys() do
      [] ->
        case Gate.setting_errors(settings) ++ on_refusal_errors(on_refusal) do
          [] ->
            {:ok,
             %{
               kind: :throttle,
               name: Map.get(settings, "name"),
               settings: Gate.settings(settings),
               on_refusal: on_refusal
             }}

          errors ->
            {:error, errors}
        end

      unknown ->
        {:error, ["unknown setting(s): #{unknown |> Enum.sort() |> Enum.join(", ")}"]}
    end
  end

  def init(nil), do: init(%{})
  def init(_settings), do: {:error, ["settings must be an object"]}

  @doc "What a refused exchange does: fail, or skip to After."
  @spec on_refusal_values() :: [String.t()]
  def on_refusal_values, do: @on_refusal

  defp on_refusal_errors(value) when value in @on_refusal, do: []

  defp on_refusal_errors(_value),
    do: ["on_refusal is #{Enum.map_join(@on_refusal, " or ", &inspect/1)}"]

  @impl true
  def requirements(_opts), do: [:request]

  @impl true
  def sides, do: [:request]

  @impl true
  # A dry run or a pipeline test takes no turn: its traffic is not the
  # partner's. A preview of an exchange the step refused refuses it again
  # (`Hold.recorded_refusal/1`), so the preview shows what the exchange
  # went through.
  def request(_request, opts, context) do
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

  # Its turn belongs to the exchange, so the process that holds it is the
  # door's (`Hold.owner/1`), not the task the step runs in, and it waits at
  # most the time the pipeline has left.
  defp enter(opts, context) do
    guard = %{
      kind: :throttle,
      tenant_id: Map.get(context, :tenant_id),
      name: opts.name || "#{Map.get(context, :pipeline_id)}/#{Map.get(context, :step)}",
      settings: opts.settings
    }

    owner = Hold.owner(context)

    case Gate.enter([guard], Map.get(context, :time_left_ms, 10_000), owner: owner, hold?: true) do
      {:ok, passes} -> hold(passes)
      {:error, type, message, retry_in_ms} -> refused(opts, type, message, retry_in_ms)
    end
  end

  defp hold(passes), do: {:hold, passes, %{held: length(passes)}}

  defp refused(%{on_refusal: "skip_to_after"}, type, message, retry_in_ms),
    do: {:skip_to_after, type, message, Gate.refusal(type, retry_in_ms)}

  defp refused(_opts, type, message, retry_in_ms),
    do: {:error, type, message, Gate.refusal(type, retry_in_ms)}

  @impl AlterneraProxy.Plugin.Provisional.Hold
  def release(passes, outcome, _context), do: Gate.leave(passes, outcome)

  # Ranked after a Circuit breaker and a Response cache: what those end at
  # once should not wait for a turn first.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def exchange_opener,
    do: %{
      close_does: "gives the turn back",
      refusal_status: "429",
      holds: "Holds until its Close in After.",
      rank: 2
    }

  # Steps and containers of this kind that give the same `name`, in any
  # of the tenant's pipelines, share one gate (`Gate`); a step without one
  # has a gate of its own.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def shared_names(%{"name" => name}) when is_binary(name) and name != "", do: [name]
  def shared_names(_settings), do: []

  @impl true
  def editor, do: AlterneraProxy.Plugins.Throttle.Editor

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  @impl true
  def describe(settings) do
    settings = settings || %{}

    rate =
      case settings do
        %{"calls" => calls, "per_ms" => per_ms} -> "#{calls} per #{per_ms} ms"
        _none -> nil
      end

    at_once =
      case Map.get(settings, "max_concurrent") do
        nil -> nil
        n -> "#{n} at a time"
      end

    case Enum.reject([rate, at_once], &is_nil/1) do
      [] -> "Throttle: the rest of the exchange"
      parts -> "Throttle the rest of the exchange: " <> Enum.join(parts, ", ")
    end
  end

  @impl true
  def raises(%{"on_refusal" => "skip_to_after"}), do: []
  def raises(_settings), do: ["throttled"]
end
