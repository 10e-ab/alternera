defmodule AlterneraWeb.Components.AlterneraModalLayoutTest do
  @moduledoc """
  The modal's buttons stay on screen however tall its body is.

  The panel is a flex column capped at the viewport: the title keeps its size,
  the body below it is the scroll container, and the `:actions` float over the
  panel's bottom-right corner. When the overlay scrolled instead, a long body
  pushed Save and Cancel below the fold. These assertions pin the structure
  that keeps them visible; the CSS itself is checked in the browser.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import AlterneraWeb.AlterneraCoreComponents, only: [alternera_modal: 1]

  defp render_with_actions do
    assigns = %{}

    ~H"""
    <.alternera_modal id="m" title="Edit thing" on_cancel="close">
      <:body>
        <form id="m-form" phx-submit="save">
          <input id="m-name" name="name" />
        </form>
      </:body>
      <:actions>
        <button id="m-save" type="submit" form="m-form">Save</button>
        <button id="m-cancel" type="button" phx-click="close">Cancel</button>
      </:actions>
    </.alternera_modal>
    """
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp render_without_actions do
    assigns = %{}

    ~H"""
    <.alternera_modal id="m" title="Read only" on_cancel="close">
      <:body>
        <p>Nothing to do here</p>
      </:body>
    </.alternera_modal>
    """
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp classes(doc, selector) do
    doc
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("class")
    |> Enum.flat_map(&String.split/1)
  end

  defp present?(doc, selector), do: not Enum.empty?(LazyHTML.query(doc, selector))

  test "the panel is a flex column capped at the viewport" do
    panel = classes(render_with_actions(), "#m-panel")

    assert "flex" in panel
    assert "flex-col" in panel
    assert "max-h-[calc(100dvh-2rem)]" in panel
    assert "sm:max-h-[calc(100dvh-4rem)]" in panel
  end

  test "the body is the scroll container and may shrink below its content" do
    body = classes(render_with_actions(), "#m-body")

    assert "overflow-y-auto" in body
    assert "flex-1" in body
    assert "min-h-0" in body
  end

  test "the actions float over the panel, outside the scrolling body" do
    doc = render_with_actions()

    assert present?(doc, "#m-panel > #m-actions #m-save")
    assert present?(doc, "#m-panel > #m-actions #m-cancel")
    refute present?(doc, "#m-body #m-save")
    refute present?(doc, "#m-body #m-actions")
    assert "absolute" in classes(doc, "#m-actions")
    assert "bottom-3" in classes(doc, "#m-actions")
    # the buttons wrap inside the panel instead of overflowing it
    assert "flex-wrap" in classes(doc, "#m-actions")
    assert "max-w-[calc(100%-3rem)]" in classes(doc, "#m-actions")
    # room for the body's last line to scroll clear of the buttons
    assert "pb-28" in classes(doc, "#m-body")
    assert "sm:pb-20" in classes(doc, "#m-body")
  end

  test "the title sits above the body, outside it" do
    doc = render_with_actions()

    assert present?(doc, "#m-panel h2#m-title")
    refute present?(doc, "#m-body #m-title")
    assert present?(doc, "[role=dialog][aria-labelledby=m-title]")
  end

  test "a submit button in the actions names the body's form" do
    doc = render_with_actions()

    assert present?(doc, "#m-body form#m-form")
    assert present?(doc, "#m-actions button[type=submit][form=m-form]")
  end

  test "the title sits left of the assistant toggle and a close button that sends on_cancel" do
    doc = render_with_actions()

    assert present?(doc, "#m-panel #m-close-x[phx-click=close][aria-label=Close]")
    assert present?(doc, "#m-panel h2#m-title + div #m-assistant-toggle + #m-close-x")
  end

  test "every modal carries the assistant toggle, hidden unless the page offers the assistant" do
    doc = render_with_actions()

    # Shown by app.css only where the navbar's #assistant-toggle exists.
    assert present?(doc, "#m-assistant-toggle.modal-assistant-toggle.hidden")

    # It clicks the navbar's toggle, so the page's LiveView gets the event
    # even from a modal another LiveView draws (the Workbench's).
    [click] =
      doc
      |> LazyHTML.query("#m-assistant-toggle")
      |> LazyHTML.attribute("phx-click")

    assert click =~ ~s("dispatch")
    assert click =~ ~s("#assistant-toggle")
    refute present?(doc, "#m-assistant-toggle[phx-target]")
  end

  test "the backdrop is light and translucent, and a click on it closes nothing" do
    doc = render_with_actions()

    assert "bg-zinc-50/90" in classes(doc, "#m-backdrop")
    assert "dark:bg-zinc-600/90" in classes(doc, "#m-backdrop")
    refute present?(doc, "#m-backdrop[phx-click]")
  end

  test "the modal animates in and out" do
    doc = render_with_actions()

    assert present?(doc, "#m[phx-mounted]")
    assert present?(doc, "#m[phx-remove]")
  end

  test "without on_cancel there is no close button" do
    assigns = %{}

    doc =
      ~H"""
      <.alternera_modal id="m" title="Busy">
        <:body>
          <p>Working</p>
        </:body>
      </.alternera_modal>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    refute present?(doc, "#m-close-x")
    assert present?(doc, "#m-panel h2#m-title")
  end

  test "no actions container is rendered without actions" do
    doc = render_without_actions()

    refute present?(doc, "#m-actions")
    refute "pb-28" in classes(doc, "#m-body")
    assert present?(doc, "#m-body p")
  end

  describe "a modal with no title" do
    # The test log level is `:none`: let the component's warning through.
    setup do
      Logger.put_module_level(AlterneraWeb.AlterneraCoreComponents, :warning)
      on_exit(fn -> Logger.delete_module_level(AlterneraWeb.AlterneraCoreComponents) end)
    end

    defp untitled(show) do
      assigns = %{show: show}

      ~H"""
      <.alternera_modal id="m" title="" show={@show} on_cancel="close">
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """
      |> rendered_to_string()
    end

    test "says it has no name only when it is shown" do
      # A dialog whose title follows what it opens for is untitled while
      # closed, and renders nothing then.
      # capture_log also catches other async tests' warnings, so look for
      # this modal's own line rather than for an empty log.
      log = capture_log([level: :warning], fn -> assert untitled(false) == "" end)
      refute log =~ ~s(alternera_modal "m")

      log = capture_log([level: :warning], fn -> untitled(true) end)
      assert log =~ ~s(alternera_modal "m" renders no visible title and no aria_label)
    end
  end
end
