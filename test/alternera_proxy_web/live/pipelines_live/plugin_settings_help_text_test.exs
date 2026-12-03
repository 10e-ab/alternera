defmodule AlterneraProxyWeb.PipelinesLive.PluginSettingsHelpTextTest do
  @moduledoc """
  A setting's help text (`PluginSettingsGroup.help_text/1`), under the
  Configuration step's plugin settings and a schedule's source settings:
  what a schema description writes between backticks is drawn as code,
  without the backticks.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.PipelinesLive.Plugins.ConfigurationEditor.PluginSettingsGroup

  test "backtick pairs become code spans, the text around them kept" do
    assert PluginSettingsGroup.code_parts("Use `file:` or `kafka:` URIs.") == [
             {:text, "Use "},
             {:code, "file:"},
             {:text, " or "},
             {:code, "kafka:"},
             {:text, " URIs."}
           ]

    assert PluginSettingsGroup.code_parts("`start` only") == [{:code, "start"}, {:text, " only"}]
    assert PluginSettingsGroup.code_parts("plain") == [{:text, "plain"}]
    assert PluginSettingsGroup.code_parts("") == []
  end

  test "a backtick without its pair stays in the text" do
    assert PluginSettingsGroup.code_parts("a `b` c ` d") == [
             {:text, "a "},
             {:code, "b"},
             {:text, " c "},
             {:text, "` d"}
           ]

    assert PluginSettingsGroup.code_parts("it's `odd") == [{:text, "it's "}, {:text, "`odd"}]
  end

  test "the help renders code spans with no backticks and no added spaces" do
    html =
      render_component(&PluginSettingsGroup.help_text/1,
        id: "x-help",
        text: "Read `delay_ms` first."
      )

    assert html =~ ~s(id="x-help")
    assert html =~ ~s(Read <code class="font-mono">delay_ms</code> first.)
    refute html =~ "`"

    # No description: an empty paragraph, as before.
    assert render_component(&PluginSettingsGroup.help_text/1, id: "y-help", text: nil) =~
             ~s(id="y-help")
  end
end
