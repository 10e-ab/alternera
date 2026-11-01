defmodule AlterneraProxy.Plugins.MapContractTest do
  @moduledoc """
  The Map plugin keeps the plugin contract, checked with the SDK's own kit
  and no proxy around (`cd packages/alternera_plugin_map && mix test`). The
  proxy's suite runs the same checks over its registry, and holds Map's
  behavioural tests.
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Map, as: MapPlugin

  plugin_contract(MapPlugin,
    settings: [
      %{"direction" => "response", "fields" => [%{"to" => "code", "from" => "Code"}]}
    ]
  )

  test "maps a body with the kit's runner" do
    opts =
      PluginTest.prepare!(MapPlugin, %{
        "direction" => "response",
        "fields" => [%{"to" => "code", "from" => "Code"}]
      })

    assert {:ok, body, %{}} = PluginTest.run(MapPlugin, :response_body, ~s({"Code": 7}), opts)
    assert Jason.decode!(body) == %{"code" => 7}
  end
end
