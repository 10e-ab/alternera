defmodule AlterneraProxy.Plugins.Throttle do
  @moduledoc """
  Throttles the rest of the exchange: in Before, the step waits for a
  turn of the named throttle (`Plugins.Guards.Gate`) and holds it until its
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
  """

  use AlterneraProxy.Plugin,
    id: "throttle",
    name: "Throttle",
    description:
      "Throttles the rest of the exchange: waits for a turn here and holds it until its Close in After. Before only.",
    feature: nil,
    docs: "../../../docs/throttle.md"

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Editing
  @behaviour AlterneraProxy.Plugin.Provisional.Hold

  alias AlterneraProxy.Plugins.ExchangeGuard

  @impl true
  def init(settings), do: ExchangeGuard.init(:throttle, settings || %{})

  @impl true
  def requirements(_opts), do: [:request]

  @impl true
  def sides, do: [:request]

  @impl true
  def request(_request, opts, context), do: ExchangeGuard.request(opts, context)

  @impl AlterneraProxy.Plugin.Provisional.Hold
  def release(passes, outcome, context), do: ExchangeGuard.release(passes, outcome, context)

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

  @impl true
  def editor, do: AlterneraProxy.Plugins.Guards.Editor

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
  def raises(settings), do: ExchangeGuard.raises(:throttle, settings)
end
