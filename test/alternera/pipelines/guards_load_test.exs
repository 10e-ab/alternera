defmodule Alternera.Pipelines.GuardsLoadTest do
  @moduledoc """
  `Pipelines.Guards.load!/0` refuses a configuration that lacks a gate for
  a kind or names a breaker without the breaker's vocabulary. The rest of
  the guards are tested async in `GuardsTest`.
  """
  # async: false — swaps `config :alternera, :guards`, which `load!/0` reads
  # from the application env, and loads the configured gates back after.
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Guards

  test "load!/0 wants a gate for each kind, and a breaker's vocabulary of the breaker" do
    configured = Application.fetch_env!(:alternera, :guards)

    try do
      Application.put_env(:alternera, :guards, Map.delete(configured, :throttle))

      assert_raise ArgumentError,
                   ~r/for throttle, which is not a loaded module/,
                   &Guards.load!/0

      # The throttle's gate has no failure_kinds/0: it cannot be a breaker.
      Application.put_env(
        :alternera,
        :guards,
        Map.put(configured, :circuit_breaker, configured.throttle)
      )

      assert_raise ArgumentError,
                   ~r/for circuit_breaker lacks failure_kinds\/0/,
                   &Guards.load!/0

      Application.put_env(:alternera, :guards, configured.throttle)
      assert_raise ArgumentError, ~r/not a map/, &Guards.load!/0
    after
      Application.put_env(:alternera, :guards, configured)
      Guards.load!()
    end
  end
end
