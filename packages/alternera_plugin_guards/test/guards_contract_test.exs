defmodule AlterneraProxy.Plugins.GuardsContractTest do
  @moduledoc """
  The Throttle and Circuit breaker steps keep the plugin contract, checked
  with the SDK's own kit and no proxy around
  (`cd packages/alternera_plugin_guards && mix test`). The proxy's suite
  runs the same checks over its registry, and holds the steps' behavioural
  tests through the runner.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.CircuitBreaker
  alias AlterneraProxy.Plugins.Throttle

  plugin_contract(Throttle, settings: [%{"max_concurrent" => 2, "name" => "contract-throttle"}])

  plugin_contract(CircuitBreaker,
    settings: [%{"failures" => 3, "on_refusal" => "skip_to_after", "name" => "contract-breaker"}]
  )

  test "a step holds its turn until it is released" do
    opts = PluginTest.prepare!(Throttle, %{"max_concurrent" => 1, "max_wait_ms" => 0})
    request = %{method: "GET", host: "example.com", url: "http://example.com/", headers: %{}}

    assert {:hold, passes, %{}} = PluginTest.run(Throttle, :request, request, opts)

    assert {:error, "throttled", _message, _meta} =
             PluginTest.run(Throttle, :request, request, opts)

    Throttle.release(passes, {:response, 200, []}, %{})
    assert {:hold, again, %{}} = PluginTest.run(Throttle, :request, request, opts)
    Throttle.release(again, {:response, 200, []}, %{})
  end
end
