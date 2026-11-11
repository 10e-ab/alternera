defmodule AlterneraProxy.Plugins.Throttle do
  @moduledoc """
  Throttles the rest of the exchange: in Before, the step waits for a
  turn of the named throttle (`Plugins.Throttle.Gate`) and holds it until its
  Close in After gives it back (`Pipelines.Constructs.Close`), so the steps after it
  in Before, the Implementation and the After steps above the Close run
  inside the turn.

      %{"id" => "erp-turn", "plugin" => "throttle",
        "settings" => %{"name" => "erp", "calls" => 10, "per_ms" => 5000}}

  The settings are a Throttle container's (`calls` per `per_ms`,
  `max_concurrent`, `max_wait_ms`, `name`); the container throttles the
  outbound calls of the steps inside it instead. No turn in time fails
  the step `throttled` (429), which a Try or On error takes. It stands in
  Before only, with its Close in After (`exchange_opener/0`).

  The step holds (`Plugin.CallAdapter`): `call/3` takes a turn and
  `leave/3` gives it back with how the exchange ended; the
  adapter brings `on_refusal` (`"fail"`, the default, raises `throttled`;
  `"skip_to_after"` answers with its 429 and `Retry-After`), the dry run, the
  pipeline test and the replayed refusal of a preview. What it shares with
  the other guard step is written out in each package, by decision, so
  neither depends on the other.
  """

  use AlterneraProxy.Plugin,
    id: "throttle",
    name: "Throttle",
    description:
      "Throttles the rest of the exchange: waits for a turn here and holds it until its Close in After. Before only.",
    feature: nil,
    docs: "../../../docs/throttle.md",
    guide: "../../../docs/guide.md",
    recipes: "../../../docs/recipes.md",
    refuses: %{"throttled" => 429}

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing

  alias AlterneraProxy.Plugins.Throttle.Gate

  @impl true
  def init(settings) when is_map(settings) do
    case Map.keys(settings) -- Gate.setting_keys() do
      [] ->
        case Gate.setting_errors(settings) do
          [] ->
            {:ok,
             %{
               kind: :throttle,
               name: Map.get(settings, "name"),
               settings: Gate.settings(settings)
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

  # Its turn belongs to the exchange, so the process that holds it is the
  # door's (`context.owner`), not the task the step runs in, and it waits at
  # most the time the pipeline has left.
  @impl true
  def call(_inputs, opts, context) do
    guard = %{
      kind: :throttle,
      tenant_id: Map.get(context, :tenant_id),
      name: opts.name || "#{Map.get(context, :pipeline_id)}/#{Map.get(context, :step)}",
      settings: opts.settings
    }

    case Gate.enter([guard], context.time_left_ms, owner: context.owner, hold?: true) do
      {:ok, passes} -> {:hold, passes, %{held: length(passes)}}
      {:error, type, message, retry_in_ms} -> {:refuse, type, message, retry_in_ms}
    end
  end

  @impl true
  def leave(passes, outcome, _context), do: Gate.leave(passes, outcome)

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
end
