defmodule Alternera.Pipelines.Guards.Unprepared do
  @moduledoc """
  What a Throttle or Circuit breaker container enters when its plugin
  could not be prepared from its settings, is not installed or is turned
  off (`Runner.Prepare`, which logs why). It refuses every call with its kind's
  refusal, so a container that cannot gate never lets calls through
  ungated. The statuses are the kinds' own (`Guards.refusal_status/1`).
  """

  alias Alternera.Pipelines.Guards

  @doc false
  def __call__ do
    refuses = Map.new(["throttled", "circuit_open"], &{&1, Guards.refusal_status(&1)})
    %{holds?: true, refuses: refuses, previews: :skip}
  end

  @doc false
  def call(_inputs, :throttle, _context),
    do: {:refuse, "throttled", "the throttle container could not be prepared", nil}

  def call(_inputs, _kind, _context),
    do: {:refuse, "circuit_open", "the circuit breaker container could not be prepared", nil}

  @doc false
  def leave(_state, _outcome, _context), do: :ok
end
