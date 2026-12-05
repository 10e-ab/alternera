defmodule Alternera.PluginsExperimentalTest do
  @moduledoc """
  An experimental plugin (Map and Command today) is installed only while
  `:alternera, :experimental_plugins` is `true`. The test suite sets it
  in `test_helper.exs`; dev and prod do not, and there the plugin is a
  plugin that is not installed: absent from the registry and the picker, a
  write with one of its steps refused, a stored one unavailable.

  The key is switched for this test's processes only: `PluginRegistry`
  reads it through `Alternera.ScopedEnv`.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Runner
  alias Alternera.Plugins

  @map_step %{
    "plugin" => "map",
    "settings" => %{"fields" => [%{"to" => "code", "from" => "Code"}]}
  }

  setup do
    Alternera.ScopedEnv.put_test_override(:experimental_plugins, false)

    {:ok, tenant_id: Alternera.TestHelpers.create_tenant().id}
  end

  test "with the flag off Map is not installed" do
    refute Plugins.Map in PluginRegistry.all()
    assert :error = PluginRegistry.fetch("map")
    assert PluginRegistry.all() == PluginRegistry.shipped()
    assert {:ok, Plugins.Script} = PluginRegistry.fetch("script")
  end

  test "with the flag off Camel is installed: it is shipped" do
    assert Plugins.Camel in PluginRegistry.shipped()
    assert {:ok, Plugins.Camel} = PluginRegistry.fetch("camel")
    assert :error = PluginRegistry.fetch("command")
  end

  test "with the flag off the WebAssembly language steps are installed: they are shipped" do
    for {id, plugin} <- [
          {"javascript", Plugins.Javascript},
          {"lua54", Plugins.Lua54},
          {"wasm_module", Plugins.WasmModule}
        ] do
      assert plugin in PluginRegistry.shipped()
      assert {:ok, ^plugin} = PluginRegistry.fetch(id)
    end
  end

  test "with the flag on Map and Command are installed after the shipped plugins" do
    Alternera.ScopedEnv.put_test_override(:experimental_plugins, true)

    assert PluginRegistry.all() == PluginRegistry.shipped() ++ [Plugins.Map, Plugins.Command]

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
