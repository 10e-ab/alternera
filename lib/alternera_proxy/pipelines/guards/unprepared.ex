defmodule AlterneraProxy.Pipelines.Guards.Unprepared do
  @moduledoc """
  What a Throttle or Circuit breaker container enters when its plugin
  could not be prepared from its settings (`Runner.Prepare`, which logs
  why). It refuses every call with its kind's
  refusal, so a container that cannot gate never lets calls through
  ungated.
  """

  @refuses %{"throttled" => 429, "circuit_open" => 503}

  @doc false
  def __call__, do: %{holds?: true, refuses: @refuses, previews: :skip}

  @doc false
  def call(_inputs, :throttle, _context),
    do: {:refuse, "throttled", "the throttle container could not be prepared", nil}

  def call(_inputs, _kind, _context),
    do: {:refuse, "circuit_open", "the circuit breaker container could not be prepared", nil}

  @doc false
  def leave(_state, _outcome, _context), do: :ok
end
