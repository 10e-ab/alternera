defmodule Alternera.Pipelines.SimulatedCall do
  @moduledoc """
  The "Prepared by" of a simulation's Real system rule: a private pipeline
  that changes each call the rule lets through just before it goes out
  (`Runner.prepare_call/3`), so a run calls a test system with that system's
  own keys and ids.

  It runs where the request's pipelines end (`Pipelines.Evaluator`), or alone
  when none matched (`Pipelines.Engine`), at both doors alike.
  """

  alias Alternera.Pipelines.Runner
  alias Alternera.Proxy.Interceptors.SimulationHook
  alias Alternera.Proxy.Simulated

  @doc "The pipeline that prepares `request`, or nil. Nil for ordinary traffic."
  @spec pipeline(map()) :: map() | nil
  def pipeline(request) do
    case request |> Map.get(:auth_info) |> Simulated.of() do
      nil -> nil
      simulated -> SimulationHook.prepared(simulated)
    end
  end

  @doc "A finished cascade with the call prepared. One no pipeline ran in is the engine's."
  @spec prepare({map(), [map()]}) :: {map(), [map()]}
  def prepare({request, []}), do: {request, []}

  def prepare({request, applied}) do
    case pipeline(request) do
      nil -> {request, applied}
      prepared -> Runner.prepare_call(request, applied, prepared)
    end
  end
end
