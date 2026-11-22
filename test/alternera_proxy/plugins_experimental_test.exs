defmodule AlterneraProxy.PluginsExperimentalTest do
  @moduledoc """
  An experimental plugin (Map, Command, JavaScript, Lua 5.4 and WebAssembly module today) is installed only while
  `:alternera_proxy, :experimental_plugins` is `true`. The test suite sets it
  in `test_helper.exs`; dev and prod do not, and there the plugin is a
  plugin that is not installed: absent from the registry and the picker, a
  write with one of its steps refused, a stored one unavailable.

  async: false — it switches the global `:experimental_plugins` app-env key
  off, which every other test reading the registry depends on.
  """
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins

  @map_step %{
    "plugin" => "map",
    "settings" => %{"fields" => [%{"to" => "code", "from" => "Code"}]}
  }

  setup do
    previous = Application.get_env(:alternera_proxy, :experimental_plugins)
    Application.put_env(:alternera_proxy, :experimental_plugins, false)

    on_exit(fn -> Application.put_env(:alternera_proxy, :experimental_plugins, previous) end)

    {:ok, tenant_id: AlterneraProxy.TestHelpers.create_tenant().id}
  end

  test "with the flag off Map is not installed" do
    refute Plugins.Map in PluginRegistry.all()
    refute Plugins.Map in PluginRegistry.available()
    assert :error = PluginRegistry.fetch("map")
    assert PluginRegistry.all() == PluginRegistry.shipped()
    assert {:ok, Plugins.Script} = PluginRegistry.fetch("script")
  end

  test "with the flag off Camel is installed: it is shipped" do
    assert Plugins.Camel in PluginRegistry.shipped()
    assert {:ok, Plugins.Camel} = PluginRegistry.fetch("camel")
    assert :error = PluginRegistry.fetch("command")
  end

  test "with the flag on Map, Command, JavaScript, Lua 5.4 and WebAssembly module are installed after the shipped plugins" do
    Application.put_env(:alternera_proxy, :experimental_plugins, true)

    assert PluginRegistry.all() ==
             PluginRegistry.shipped() ++
               [
                 Plugins.Map,
                 Plugins.Command,
                 Plugins.Javascript,
                 Plugins.Lua54,
                 Plugins.WasmModule
               ]

    assert {:ok, Plugins.Map} = PluginRegistry.fetch("map")
  end

  test "a write with a Map step is refused as not installed", %{tenant_id: tenant_id} do
    assert {:error, %Ash.Error.Invalid{} = error} =
             Pipeline
             |> Ash.Changeset.for_create(:create, %{
               tenant_id: tenant_id,
               name: "map",
               host_pattern: "api.example.com",
               implementation: [%{"id" => "upstream", "type" => "upstream"}],
               after: [@map_step]
             })
             |> Ash.create(authorize?: false, tenant: tenant_id)

    assert Exception.message(error) =~
             ~s{after step after/0: plugin "map" is not installed}
  end

  test "a stored Map step is unavailable and never runs" do
    capture_log(fn ->
      assert %{flow: %{response: [%{module: nil, error: [error]}]}} =
               Runner.prepare(%{on_send: [@map_step]})

      assert error == ~s{plugin "map" is not installed}
    end)
  end
end
