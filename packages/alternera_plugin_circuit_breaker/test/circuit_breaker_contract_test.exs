defmodule AlterneraProxy.Plugins.CircuitBreakerContractTest do
  @moduledoc """
  The Circuit breaker step keeps the plugin contract, checked with the
  SDK's own kit and no proxy around (`cd
  packages/alternera_plugin_circuit_breaker && mix test`). The proxy's suite
  runs the same checks over its registry, and holds the step's behavioural
  tests through the runner.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.CircuitBreaker

  @request %{method: "GET", host: "example.com", url: "http://example.com/", headers: %{}}

  plugin_contract(CircuitBreaker,
    settings: [%{"failures" => 3, "on_refusal" => "skip_to_after", "name" => "contract-breaker"}]
  )

  defp name, do: "breaker-#{System.unique_integer([:positive])}"

  test "a failure at the Close opens the circuit, which refuses the next exchange" do
    opts = PluginTest.prepare!(CircuitBreaker, %{"failures" => 1, "name" => name()})

    assert {:hold, passes, %{}} = PluginTest.run(CircuitBreaker, :request, @request, opts)
    CircuitBreaker.release(passes, {:response, 502, []}, %{})

    assert {:error, "circuit_open", message, %{status: 503, retry_after_ms: ms}} =
             PluginTest.run(CircuitBreaker, :request, @request, opts)

    assert message =~ "is open"
    assert is_integer(ms)
  end

  test "on_refusal skip_to_after answers the refusal and skips to After" do
    settings = %{"failures" => 1, "on_refusal" => "skip_to_after", "name" => name()}
    opts = PluginTest.prepare!(CircuitBreaker, settings)

    assert {:hold, passes, %{}} = PluginTest.run(CircuitBreaker, :request, @request, opts)
    CircuitBreaker.release(passes, {:error, "timeout"}, %{})

    assert {:skip_to_after, "circuit_open", _message, %{status: 503}} =
             PluginTest.run(CircuitBreaker, :request, @request, opts)

    assert CircuitBreaker.raises(settings) == []
    assert CircuitBreaker.raises(%{}) == ["circuit_open"]
  end

  test "init/1 refuses an unknown setting and an outcome it does not know" do
    assert {:error, ["unknown setting(s): max_concurrent"]} =
             CircuitBreaker.init(%{"max_concurrent" => 1})

    assert {:error, ["on lists outcomes of " <> _]} = CircuitBreaker.init(%{"on" => ["nope"]})
  end

  test "shared_names/1 is the name its gate is shared under, none when blank" do
    assert CircuitBreaker.shared_names(%{"name" => "erp"}) == ["erp"]
    assert CircuitBreaker.shared_names(%{"name" => ""}) == []
    assert CircuitBreaker.shared_names(%{}) == []
  end
end
