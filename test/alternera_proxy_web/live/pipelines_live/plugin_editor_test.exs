defmodule AlterneraProxyWeb.PipelinesLive.PluginEditorTest do
  @moduledoc """
  The contract of a step editor in a package: `Plugin.Editor.props/0` is what
  `StepBodies` really passes, and a plugin's own LiveComponent reaches the
  pipeline editor through `step_editor/1`.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugin.Editor
  alias AlterneraProxy.Plugins.Map, as: MapPlugin
  alias AlterneraProxy.Plugins.Script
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
    assert length(Editor.props()) == 29
  end

  test "the Map plugin's editor/0 is its own LiveComponent, passed on" do
    module = MapPlugin.editor()

    assert StepBodies.step_editor(MapPlugin) == module
    assert Code.ensure_loaded?(module)
    assert function_exported?(module, :render, 1)
  end

  test "Script's editor is a LiveComponent of its own that names no web module" do
    module = Script.editor()

    assert StepBodies.step_editor(Script) == module

    refute File.read!(
             "packages/alternera_plugin_script/lib/alternera_proxy/plugins/script/editor.ex"
           ) =~ "AlterneraProxyWeb"
  end

  test "section_toggle/1 is free of presence until a heading or editing asks for it" do
    assigns = %{}

    plain =
      rendered_to_string(~H|<Editor.section_toggle id="s">Configuration</Editor.section_toggle>|)

    assert plain =~ ~s(id="s-toggle")
    assert plain =~ ~s(data-fold-kind="configuration")
    refute plain =~ "data-settings-heading"

    headed =
      rendered_to_string(~H"""
      <Editor.section_toggle id="s">
        Configuration<:heading><span id="who" /></:heading>
      </Editor.section_toggle>
      """)

    assert headed =~ "data-settings-heading"
    assert headed =~ ~s(id="who")
  end

  test "section_toggle/1 given editing_in draws the others through the host's component" do
    assigns = %{
      editing: %{
        node: "n1",
        clients: [%{id: "c1", name: "Ann", mode: "edit", client_kind: "user", focus: "n1"}]
      }
    }

    html =
      rendered_to_string(~H"""
      <Editor.section_toggle id="s" editing={@editing}>Configuration</Editor.section_toggle>
      """)

    assert html =~ "data-settings-heading"
    assert html =~ ~s(id="s-editing")
    assert html =~ ~s(data-editing-client="c1")
    assert html =~ "Ann, editing — in this step&#39;s configuration"

    # Nobody else there: no chips, but the line still keeps the card's own off.
    assigns = %{editing: %{node: "n1", clients: []}}

    alone =
      rendered_to_string(~H"""
      <Editor.section_toggle id="s" editing={@editing}>Configuration</Editor.section_toggle>
      """)

    assert alone =~ "data-settings-heading"
    refute alone =~ ~s(id="s-editing")
  end

  test "copy_button/1 copies what a selector finds, on the proxy's hook" do
    assigns = %{}

    html = rendered_to_string(~H|<Editor.copy_button id="c" selector="#field" title="Copy it" />|)

    assert html =~ ~s(phx-hook="CopyContent")
    assert html =~ ~s(data-copy-selector="#field")
    assert html =~ ~s(aria-label="Copy it")
  end
end
