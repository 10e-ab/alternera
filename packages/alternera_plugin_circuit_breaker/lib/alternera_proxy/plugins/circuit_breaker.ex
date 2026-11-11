defmodule AlterneraProxy.Plugins.CircuitBreaker do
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

  use AlterneraProxy.Plugin,
    id: "circuit_breaker",
    name: "Circuit breaker",
    description:
      "Guards the rest of the exchange: refuses while the breaker is open, and its Close in After counts the response's status. Before only.",
    feature: nil,
    docs: "../../../docs/circuit_breaker.md",
    guide: "../../../docs/guide.md",
    recipes: "../../../docs/recipes.md",
    refuses: %{"circuit_open" => 503}

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing

  alias AlterneraProxy.Plugins.CircuitBreaker.Gate

  @impl true
  def init(settings) when is_map(settings) do
    case Map.keys(settings) -- Gate.setting_keys() do
      [] ->
        case Gate.setting_errors(settings) do
          [] ->
            {:ok,
             %{
               kind: :circuit_breaker,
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

  # As a step, its pass belongs to the exchange, so the process that holds
  # it is the door's (`context.owner`), not the task the step runs in, and
  # it is reported from its Close or from wherever the exchange ends
  # (`hold?`). Around one outbound call (`context.per_call?`), the call's.
  @impl true
  def call(_inputs, opts, context) do
    guard = %{
      kind: :circuit_breaker,
      tenant_id: Map.get(context, :tenant_id),
      name: opts.name || "#{Map.get(context, :pipeline_id)}/#{Map.get(context, :step)}",
      settings: opts.settings
    }

    hold? = Map.get(context, :per_call?) != true

    case Gate.enter([guard], context.time_left_ms, owner: context.owner, hold?: hold?) do
      {:ok, passes} -> {:hold, passes, %{held: length(passes)}}
      {:error, type, message, retry_in_ms} -> {:refuse, type, message, retry_in_ms}
    end
  end

  @impl true
  def leave(passes, outcome, _context), do: Gate.leave(passes, outcome)

  # Ranked before a Throttle, so an open circuit refuses without waiting
  # for a turn, and after a Response cache.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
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
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def shared_names(%{"name" => name}) when is_binary(name) and name != "", do: [name]
  def shared_names(_settings), do: []

  @impl true
  def editor, do: AlterneraProxy.Plugins.CircuitBreaker.Editor

  @impl AlterneraProxy.Plugin.Provisional.Editing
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
