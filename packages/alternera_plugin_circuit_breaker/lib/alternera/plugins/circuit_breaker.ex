defmodule Alternera.Plugins.CircuitBreaker do
  @moduledoc """
  Guards the rest of the exchange with a circuit breaker: in Before, the
  step asks the named breaker (`Plugins.CircuitBreaker.Gate`) for a pass, refused
  `circuit_open` (503) while it is open, and its Close in After
  (`Pipelines.Constructs.Close`) reports the status the Implementation answered, as
  it reached After, whatever an After step above the Close made of it.

      %{"id" => "erp-breaker", "plugin" => "circuit_breaker",
        "settings" => %{"name" => "erp", "failures" => 5, "open_ms" => 30000}}

  The settings are a Circuit breaker container's (`failures`, `open_ms`,
  `trial_calls`, `on`, `name`); the container guards the outbound calls
  of the steps inside it instead. An exchange that fails before the Close
  reports its error; one that ends without a response counts as neither.
  It stands in Before only, with its Close in After
  (`exchange_opener/0`).

  The step holds (`Plugin.CallAdapter`): `call/3` asks for a pass and
  `leave/3` reports how the exchange ended; the adapter
  brings `on_refusal` (`"fail"`, the default, raises `circuit_open`;
  `"skip_to_after"` answers with its 503 and `Retry-After`), the dry run, the
  pipeline test and the replayed refusal of a preview. A container enters
  the same pair around each outbound call (`CallAdapter.enter_all/2`,
  `context.per_call?`). What it shares with the other guard step is
  written out in each package, by decision, so neither depends on the
  other.
  """

  use Alternera.Plugin,
    id: "circuit_breaker",
    name: "Circuit breaker",
    description:
      "Guards the rest of the exchange: refuses while the breaker is open, and its Close in After counts the response's status. Before only.",
    docs: "../../../docs/circuit_breaker.md",
    guide: "../../../docs/guide.md",
    recipes: "../../../docs/recipes.md",
    refuses: %{"circuit_open" => 503},
    settings: :cast,
    inline: true

  @behaviour Alternera.Plugin.Provisional.Analysis
  @behaviour Alternera.Plugin.Provisional.Editing

  alias Alternera.Plugins.CircuitBreaker.Gate

  # A Circuit breaker container's settings (`Gate`), which the step
  # shares; the container checks its own against this schema too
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
          "Steps and containers with the same name share one circuit across the tenant's pipelines; none gives the step a circuit of its own."
      },
      %{
        key: "failures",
        type: :integer,
        required: false,
        range: {1, 1_000},
        default: 5,
        label: "Failures",
        description: "Failed exchanges in a row that open the circuit."
      },
      %{
        key: "open_ms",
        type: :integer,
        required: false,
        range: {100, 3_600_000},
        default: 30_000,
        label: "Open for (ms)",
        description: "How long the circuit stays open before trial calls go through."
      },
      %{
        key: "trial_calls",
        type: :integer,
        required: false,
        range: {1, 100},
        default: 1,
        label: "Trial calls",
        description: "Calls let through while half open, to decide whether it closes."
      },
      %{
        key: "on",
        type: :list,
        item: :string,
        required: false,
        min_items: 1,
        label: "Counts as a failure",
        description:
          "The outcomes counted as failures, of #{Enum.join(Gate.failure_kinds(), ", ")}; none set counts #{Enum.join(Gate.default_failures(), ", ")}."
      }
    ]
  end

  # The schema says `on` is a list of text; which words it takes is the
  # gate's (`Gate.on_errors/1`, the container's check too).
  @impl true
  def settings_opts(%{values: values}) do
    case Gate.on_errors(values) do
      [] ->
        {:ok, %{kind: :circuit_breaker, name: values["name"], settings: Gate.settings(values)}}

      errors ->
        {:error, errors}
    end
  end

  # As a step, its pass belongs to the exchange, so the process that holds
  # it is the door's (`context.owner`), not the task the step runs in, and
  # it is reported from its Close or from wherever the exchange ends
  # (`hold?`). Around one outbound call (`context.per_call?`), the call's.
  @impl true
  def call(_inputs, opts, context) do
    guard = %{
      kind: :circuit_breaker,
      tenant_id: Map.get(context, :tenant_id),
      # The environment whose state it is, or a draft's own space.
      environment_id: Map.get(context, :gate_environment_id, Map.get(context, :environment_id)),
      name: opts.name || "#{Map.get(context, :pipeline_id)}/#{Map.get(context, :step)}",
      settings: opts.settings
    }

    hold? = Map.get(context, :per_call?) != true

    # The breaker answers from memory; one too busy to lets the call through,
    # which must be said before the step's time is up (`inline: true`): the
    # runner discards what a step answers later.
    answer_ms = max(div(context.time_left_ms * 9, 10), 1)
    opts = [owner: context.owner, hold?: hold?, answer_ms: answer_ms]

    case Gate.enter([guard], context.time_left_ms, opts) do
      {:ok, passes} -> {:hold, passes, %{held: length(passes)}}
      {:error, type, message, retry_in_ms} -> {:refuse, type, message, retry_in_ms}
    end
  end

  @impl true
  def leave(passes, outcome, _context), do: Gate.leave(passes, outcome)

  # Ranked before a Throttle, so an open circuit refuses without waiting
  # for a turn, and after a Response cache.
  @impl Alternera.Plugin.Provisional.Analysis
  def exchange_opener,
    do: %{
      close_does: "counts the response status",
      refusal_status: "503",
      holds: "Holds until its Close in After.",
      rank: 1
    }

  # Steps and containers of this kind that give the same `name`, in any
  # of the tenant's pipelines, share one gate (`Gate`); a step without one
  # has a gate of its own.
  @impl Alternera.Plugin.Provisional.Analysis
  def shared_names(%{"name" => name}) when is_binary(name) and name != "", do: [name]
  def shared_names(_settings), do: []

  @impl true
  def editor, do: Alternera.Plugins.CircuitBreaker.Editor

  @impl Alternera.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  @impl true
  def describe(settings) do
    case settings || %{} do
      %{"failures" => failures} ->
        "Circuit breaker on the rest of the exchange: opens after #{failures} failures"

      _settings ->
        "Circuit breaker on the rest of the exchange"
    end
  end
end
