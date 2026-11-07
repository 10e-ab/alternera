defmodule AlterneraProxy.Plugin.Editor.ConditionsTest do
  @moduledoc """
  `Plugin.Editor.Conditions` draws the host's condition editor
  (`config :alternera_plugin_editor, :conditions`), and stands back without
  one, as in a plugin's own tests.

  async: false: one test unsets the application env.
  """
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugin.Editor.Conditions
  alias AlterneraProxyWeb.Components.ConditionEditor

  test "the types and a new condition are the host's" do
    assert Conditions.types("request") == ConditionEditor.node_types("request")
    assert Conditions.types("response") == ConditionEditor.node_types("response")
    assert Conditions.default_condition("method") == ConditionEditor.default_condition("method")
  end

  test "the picker and the rows are the host's" do
    picker =
      render_component(&Conditions.picker/1,
        id: "p",
        owner: "skip_lookup_when",
        types: [{"Method", "method"}],
        target: nil
      )

    assert picker =~ ~s(name="node_condition_type[skip_lookup_when]")

    rows =
      render_component(&Conditions.rows/1,
        conditions: %{"skip_lookup_when-0" => %{"type" => "method", "value" => "POST"}},
        target: nil,
        id_prefix: "c-"
      )

    assert rows =~ ~s(id="c-skip_lookup_when-0")
  end

  test "without a host it draws a note and answers no types" do
    host = Application.fetch_env!(:alternera_plugin_editor, :conditions)
    Application.delete_env(:alternera_plugin_editor, :conditions)
    on_exit(fn -> Application.put_env(:alternera_plugin_editor, :conditions, host) end)

    assert Conditions.types("request") == []
    assert Conditions.default_condition("method") == %{"type" => "method", "value" => ""}

    assert render_component(&Conditions.rows/1, conditions: %{}, target: nil, id_prefix: "c-") =~
             "edited in the pipeline editor"
  end
end
