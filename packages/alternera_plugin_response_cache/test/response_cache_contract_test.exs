defmodule AlterneraProxy.Plugins.ResponseCacheContractTest do
  @moduledoc """
  The Response cache step keeps the plugin contract, checked with the SDK's
  own kit and no proxy around
  (`cd packages/alternera_plugin_response_cache && mix test`). The proxy's
  suite runs the step through the runner.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Provisional.ResponseCache, as: Cache
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.ResponseCache

  plugin_contract(ResponseCache,
    settings: [%{"ttl" => 60, "key" => "${method} ${path}", "on_miss" => "fail"}]
  )

  test "its request phase asks the proxy to look the request up" do
    opts = PluginTest.prepare!(ResponseCache, %{"ttl" => 60})
    request = %{method: "GET", host: "example.com", url: "http://example.com/", headers: %{}}

    assert {:look_up_response, %{type: :cache, key: key, ttl: 60, on_miss: "run"}} =
             PluginTest.run(ResponseCache, :request, request, opts)

    assert key == Cache.default_key()
  end

  test "init/1 refuses an unknown setting and an unknown on_miss" do
    assert {:error, ["unknown setting(s): nope"]} = ResponseCache.init(%{"nope" => 1})
    assert {:error, [_message]} = ResponseCache.init(%{"on_miss" => "later"})
  end

  test "its flow checks run on the test host" do
    step = %{
      "plugin" => "response_cache",
      "id" => "c",
      "on_error" => "continue",
      "settings" => %{"store_when" => [%{}], "skip_lookup_when" => "x"}
    }

    assert ResponseCache.flow_errors(step, %{section: :before, side: :request}) == [
             ~s(a Response cache step fails on a miss only with on_miss "fail"; it takes no other on_error),
             "skip_lookup_when must be a list of conditions",
             "store_when, condition 1: a condition needs a type"
           ]
  end

  test "its cache settings are the stored ones without on_miss" do
    assert ResponseCache.cache_settings(%{"key" => "k", "on_miss" => "fail"}) == %{"key" => "k"}
  end
end
