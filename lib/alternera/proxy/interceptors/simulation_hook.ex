defmodule Alternera.Proxy.Interceptors.SimulationHook do
  @moduledoc """
  What the proxy asks of the simulator (`Proxy.Interceptors`): whether a
  request belongs to a run, what answers it, and whether it may be sent on.
  The doors ask through `Proxy.Simulated`.
  """

  alias Alternera.Proxy.Simulated

  @callback arrive(String.t(), String.t()) :: Simulated.t() | nil
  @callback decide(Simulated.t(), map()) :: Simulated.t()
  @callback dial(Simulated.t(), String.t(), String.t(), :inet.port_number() | nil, term()) ::
              :ok | {:hold, pos_integer()} | {:refuse, Simulated.refusal()}
  # Keeps a place in the host's rate for the `dial/5` that names `ref`.
  @callback keep_place(Simulated.t(), String.t(), term()) :: :ok

  # Sends `pid` `:simulation_over` when the run ends, until told not to.
  @callback watch_end(Simulated.t(), pid()) :: :ok
  @callback unwatch_end(Simulated.t(), pid()) :: :ok

  # The pipeline a Real system rule prepares each call with, ready to run.
  @callback prepared(Simulated.t()) :: map() | nil
  # Whether a step that reaches outside the proxy by itself may run.
  @callback step_allowed?(Simulated.t(), String.t() | nil, String.t() | nil) :: boolean()

  # The run's results.
  @callback count(Simulated.t(), map()) :: :ok
  @callback held(Simulated.t(), String.t(), non_neg_integer()) :: :ok

  # What a run's requests hand on to later ones, by the key a script makes
  # (`Proxy.Simulated.link_get/2`).
  @callback link_get(String.t(), String.t()) ::
              {:ok, term()} | :failed | :wait | :none | :error
  @callback link_put(String.t(), String.t(), term(), boolean()) ::
              :ok | :error | {:error, atom()}

  @callback children() :: [Supervisor.child_spec() | module() | {module(), term()}]

  @compile {:inline, impl: 0}
  defp impl, do: :persistent_term.get(__MODULE__)

  @doc "Registers the implementation (`Proxy.Interceptors.load!/0`)."
  @spec register(module()) :: :ok
  def register(module), do: :persistent_term.put(__MODULE__, module)

  def arrive(tenant_id, trace_id), do: impl().arrive(tenant_id, trace_id)
  def decide(simulated, request), do: impl().decide(simulated, request)

  def dial(simulated, method, host, port, ref),
    do: impl().dial(simulated, method, host, port, ref)

  def keep_place(simulated, host, ref), do: impl().keep_place(simulated, host, ref)
  def watch_end(simulated, pid), do: impl().watch_end(simulated, pid)
  def unwatch_end(simulated, pid), do: impl().unwatch_end(simulated, pid)
  def prepared(simulated), do: impl().prepared(simulated)

  def step_allowed?(simulated, pipeline_id, step_id),
    do: impl().step_allowed?(simulated, pipeline_id, step_id)

  def count(simulated, facts), do: impl().count(simulated, facts)
  def held(simulated, host, ms), do: impl().held(simulated, host, ms)
  def link_get(tenant_id, key), do: impl().link_get(tenant_id, key)

  def link_put(tenant_id, key, value, dry_run?),
    do: impl().link_put(tenant_id, key, value, dry_run?)

  def children, do: impl().children()
end
