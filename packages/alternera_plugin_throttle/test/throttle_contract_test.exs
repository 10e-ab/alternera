defmodule AlterneraProxy.Plugins.ThrottleContractTest do
  @moduledoc """
  The Throttle step keeps the plugin contract, checked with the SDK's own
  kit and no proxy around (`cd packages/alternera_plugin_throttle && mix
  test`). The proxy's suite runs the same checks over its registry, and
  holds the step's behavioural tests through the runner.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Throttle

  @request %{method: "GET", host: "example.com", url: "http://example.com/", headers: %{}}

  plugin_contract(Throttle,
    settings: [
      %{"max_concurrent" => 2, "name" => "contract-throttle"},
      %{"calls" => 5, "per_ms" => 1_000, "on_refusal" => "skip_to_after"}
    ]
  )

  test "a step holds its turn until it is released" do
    step = PluginTest.step!(Throttle, %{"max_concurrent" => 1, "max_wait_ms" => 0})

    assert {:hold, passes, %{}} = PluginTest.run_step(step, :request, @request)

    assert {:error, "throttled", _message, %{status: 429}} =
             PluginTest.run_step(step, :request, @request)

    PluginTest.release(Throttle, passes, {:response, 200, []})
    assert {:hold, again, %{}} = PluginTest.run_step(step, :request, @request)
    PluginTest.release(Throttle, again, {:response, 200, []})
  end

  test "on_refusal skip_to_after answers the refusal and skips to After" do
    settings = %{"max_concurrent" => 1, "max_wait_ms" => 0, "on_refusal" => "skip_to_after"}
    step = PluginTest.step!(Throttle, settings)

    assert {:hold, passes, %{}} = PluginTest.run_step(step, :request, @request)

    assert {:skip_to_after, "throttled", _message, %{status: 429}} =
             PluginTest.run_step(step, :request, @request)

    PluginTest.release(Throttle, passes, {:response, 200, []})
    assert Throttle.raises(settings) == []
    assert Throttle.raises(%{}) == [{"throttled", 429}]
  end

  test "init/1 refuses an unknown setting, a bad on_refusal and a throttle with no rule" do
    assert {:error, ["unknown setting(s): failures"]} =
             Throttle.init(%{"max_concurrent" => 1, "failures" => 3})

    assert {:error, [~s(on_refusal is "fail" or "skip_to_after")]} =
             PluginTest.init(Throttle, %{"max_concurrent" => 1, "on_refusal" => "later"})

    assert {:error, ["a throttle needs calls with per_ms, max_concurrent or both"]} =
             Throttle.init(%{})
  end

  test "a dry run and a pipeline test take no turn" do
    step = PluginTest.step!(Throttle, %{"max_concurrent" => 1, "max_wait_ms" => 0})

    for context <- [%{dry_run?: true}, %{test_run?: true}] do
      context = PluginTest.context(Map.put(context, :phase, :request))
      assert {:hold, :none, %{entered: false}} = PluginTest.run_step(step, :request, @request, context)
    end
  end

  test "shared_names/1 is the name its gate is shared under, none when blank" do
    assert Throttle.shared_names(%{"name" => "erp"}) == ["erp"]
    assert Throttle.shared_names(%{"name" => ""}) == []
    assert Throttle.shared_names(%{}) == []
  end
end
