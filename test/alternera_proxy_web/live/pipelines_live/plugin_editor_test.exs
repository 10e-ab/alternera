defmodule AlterneraProxyWeb.PipelinesLive.PluginEditorTest do
  @moduledoc """
  The contract of a step editor in a package: `Plugin.Editor.props/0` is what
  `StepBodies` really passes, and a plugin's own LiveComponent reaches the
  pipeline editor through `step_editor/1`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Editor
  alias AlterneraProxy.Plugins.Map, as: MapPlugin
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepBodies

  @step_bodies "lib/alternera_proxy_web/live/pipelines_live/editor/step_bodies.ex"

  defp passed_props do
    [_before, tag] =
      @step_bodies
      |> File.read!()
      |> String.split("<.live_component\n", parts: 2)

    [attributes, _after] = String.split(tag, "/>", parts: 2)

    ~r/^\s*([a-z_]+\??)=\{/m
    |> Regex.scan(attributes, capture: :all_but_first)
    |> List.flatten()
    |> Enum.map(&String.to_atom/1)
    |> List.delete(:module)
  end

  test "props/0 are the assigns StepBodies passes every step editor" do
    assert Editor.props() == passed_props()
    assert length(Editor.props()) == 24
  end

  test "the Map plugin's editor/0 is its own LiveComponent, passed on" do
    module = MapPlugin.editor()

    assert StepBodies.step_editor(MapPlugin) == module
    assert Code.ensure_loaded?(module)
    assert function_exported?(module, :render, 1)
  end
end
