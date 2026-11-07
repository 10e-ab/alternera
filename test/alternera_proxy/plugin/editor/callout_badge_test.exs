defmodule AlterneraProxy.Plugin.Editor.CalloutBadgeTest do
  @moduledoc """
  The callout and badge a plugin's editor draws (`Plugin.Editor.callout/1`,
  `badge/1`) are the proxy's own `<.callout>` and `<.alternera_badge>`.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugin.Editor
  alias AlterneraProxyWeb.Components.Callout

  test "a callout keeps the colour in its stripe, icon and title, not its background" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <Editor.callout kind={:warning} size={:sm} id="c">
        <:title>No hosts</:title>
        Nothing is configured.
      </Editor.callout>
      """)

    assert html =~ ~s(id="c")
    assert html =~ "border-l-amber-500"
    assert html =~ "hero-exclamation-triangle"
    assert html =~ "No hosts"
    assert html =~ "gap-2 p-2 text-xs"
    refute html =~ "bg-amber"
  end

  test "the proxy's callout is the editor's" do
    for kind <- [:info, :warning, :error, :success] do
      assigns = %{kind: kind}

      assert rendered_to_string(~H"""
             <Callout.callout kind={@kind} icon={nil}>Body</Callout.callout>
             """) ==
               rendered_to_string(~H"""
               <Editor.callout kind={@kind} icon={nil}>Body</Editor.callout>
               """)

      assert Callout.accent(kind) == Editor.callout_accent(kind)
    end
  end

  test "a badge is an alternera-pill of its colour, round as a pill" do
    assigns = %{}

    assert rendered_to_string(~H"""
           <Editor.badge color="sky" variant="pill" title="t">Recorded</Editor.badge>
           """) =~
             ~r/class="alternera-pill alternera-pill-round alternera-pill-sky".*title="t".*Recorded/s
  end

  test "every badge colour has its pill class in the stylesheet" do
    css = File.read!("assets/css/app.css")

    for color <- Editor.badge_colors() do
      assert css =~ ".alternera-pill-#{color}", "no .alternera-pill-#{color} in app.css"
    end
  end
end
