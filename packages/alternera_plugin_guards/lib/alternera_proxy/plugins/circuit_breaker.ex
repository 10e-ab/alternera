defmodule AlterneraProxy.Plugins.CircuitBreaker do
  @moduledoc """
  Guards the rest of the exchange with a circuit breaker: in Before, the
  step asks the named breaker (`Plugins.Guards.Gate`) for a pass, refused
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
  (`exchange_opener/0`).
  """

  use AlterneraProxy.Plugin,
    id: "circuit_breaker",
    name: "Circuit breaker",
    description:
      "Guards the rest of the exchange: refuses while the breaker is open, and its Close in After counts the response's status. Before only.",
    feature: nil,
    docs: "../../../docs/circuit_breaker.md"

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing
  @behaviour AlterneraProxy.Plugin.Provisional.Hold

  alias AlterneraProxy.Plugins.ExchangeGuard

  @impl true
  def init(settings), do: ExchangeGuard.init(:circuit_breaker, settings || %{})

  @impl true
  def requirements(_opts), do: [:request]

  @impl true
  def sides, do: [:request]

  @impl true
  def request(_request, opts, context), do: ExchangeGuard.request(opts, context)

  @impl AlterneraProxy.Plugin.Provisional.Hold
  def release(passes, outcome, context), do: ExchangeGuard.release(passes, outcome, context)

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

  @impl true
  def editor, do: AlterneraProxy.Plugins.Guards.Editor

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

  @impl true
  def raises(settings), do: ExchangeGuard.raises(:circuit_breaker, settings)
end
