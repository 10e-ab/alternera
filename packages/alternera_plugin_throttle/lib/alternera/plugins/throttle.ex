defmodule Alternera.Plugins.Throttle do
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

  use Alternera.Plugin,
    id: "throttle",
    name: "Throttle",
    description:
      "Throttles the rest of the exchange: waits for a turn here and holds it until its Close in After. Before only.",
    docs: "../../../docs/throttle.md",
    guide: "../../../docs/guide.md",
    recipes: "../../../docs/recipes.md",
    refuses: %{"throttled" => 429},
    settings: :cast

  @behaviour Alternera.Plugin.Provisional.Analysis
  @behaviour Alternera.Plugin.Provisional.Editing

  alias Alternera.Plugins.Throttle.Gate

  # A Throttle container's settings (`Gate`), which the step shares; the
  # container checks its own against this schema too
  # (`Gate.setting_errors/1`), so the two cannot drift.
  @impl true
  def settings_schema do
    [
      %{
        key: "name",
        type: :string,
        required: false,
        min_length: 1,
        max_length: 100,
        trim: true,
        label: "Name",
        description:
          "Steps and containers with the same name share their turns across the tenant's pipelines; none gives the step a throttle of its own."
      },
      %{
        key: "calls",
        type: :integer,
        required: false,
        range: {1, 10_000},
        label: "Calls",
        description: "Turns given per Period."
      },
      %{
        key: "per_ms",
        type: :integer,
        required: false,
        range: {1, 3_600_000},
        label: "Period (ms)",
        description: "The period Calls counts over, in milliseconds."
      },
      %{
        key: "max_concurrent",
        type: :integer,
        required: false,
        range: {1, 10_000},
        label: "Max at a time",
        description: "Turns held at once."
      },
      %{
        key: "max_wait_ms",
        type: :integer,
        required: false,
        range: {0, 300_000},
        default: 10_000,
        label: "Max wait (ms)",
        description: "How long the step waits for a turn before it fails throttled."
      }
    ]
  end

  # A rate (calls with per_ms), a cap or both. The second rule names the
  # three keys apart: grouped as `[["calls", "per_ms"], "max_concurrent"]`
  # it would refuse a half-set rate a second time, beside the first.
  @impl true
  def settings_rules,
    do: [
      {:together, ["calls", "per_ms"]},
      {:at_least_one, ["calls", "per_ms", "max_concurrent"]}
    ]

  @impl true
  def settings_opts(%{values: values}),
    do: {:ok, %{kind: :throttle, name: values["name"], settings: Gate.settings(values)}}

  # Its turn belongs to the exchange, so the process that holds it is the
  # door's (`context.owner`), not the task the step runs in, and it waits at
  # most the time the pipeline has left.
  @impl true
  def call(_inputs, opts, context) do
    guard = %{
      kind: :throttle,
      tenant_id: Map.get(context, :tenant_id),
      # The environment whose state it is, or a draft's own space.
      environment_id: Map.get(context, :gate_environment_id, Map.get(context, :environment_id)),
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

  @impl Alternera.Plugin.Provisional.Analysis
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
  @impl Alternera.Plugin.Provisional.Analysis
  def shared_names(%{"name" => name}) when is_binary(name) and name != "", do: [name]
  def shared_names(_settings), do: []

  @impl true
  def editor, do: Alternera.Plugins.Throttle.Editor

  @impl Alternera.Plugin.Provisional.Editing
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
