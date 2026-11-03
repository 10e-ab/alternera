defmodule AlterneraProxy.Plugins.CircuitBreaker do
  @moduledoc """
  Guards the rest of the exchange with a circuit breaker: in Before, the
  step asks the named breaker (`Pipelines.Guards`) for a pass, refused
  `circuit_open` (503) while it is open, and its Close in After
  (`Plugins.Close`) reports the status the Implementation answered, as
  it reached After, whatever an After step above the Close made of it.

      %{"id" => "erp-breaker", "plugin" => "circuit_breaker",
        "settings" => %{"name" => "erp", "failures" => 5, "open_ms" => 30000}}

  The settings are a Circuit breaker container's (`failures`, `open_ms`,
  `trial_calls`, `on`, `name`); the container guards the outbound calls
  of the steps inside it instead. An exchange that fails before the Close
  reports its error; one that ends without a response counts as neither.
  It stands in Before only, with its Close in After
  (`Pipelines.FlowCheck`).
  """

  use AlterneraProxy.Plugin,
    id: "circuit_breaker",
    name: "Circuit breaker",
    description:
      "Guards the rest of the exchange: refuses while the breaker is open, and its Close in After counts the response's status. Before only.",
    feature: nil

  alias AlterneraProxy.Plugins.ExchangeGuard

  @impl true
  def init(settings), do: ExchangeGuard.init(:circuit_breaker, settings || %{})

  @impl true
  def requirements(_opts), do: [:request]

  @impl true
  def sides, do: [:request]

  @impl true
  def request(_request, opts, context), do: ExchangeGuard.request(opts, context)

  @impl true
  def editor, do: {:builtin, :exchange_guard}

  @impl true
  def describe(settings) do
    case settings || %{} do
      %{"failures" => failures} ->
        "Circuit breaker on the rest of the exchange: opens after #{failures} failures"

      _settings ->
        "Circuit breaker on the rest of the exchange"
    end
  end

  @impl true
  def raises(settings), do: ExchangeGuard.raises(:circuit_breaker, settings)
end
