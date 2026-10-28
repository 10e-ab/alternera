defmodule AlterneraProxyWeb.Components.AlterneraModalStackTest do
  @moduledoc """
  A modal with a `stack_key` joins the browser tab's modal stack: it carries
  the strip the `ModalStack` hook draws (assets/js/hooks/modal_stack.js),
  with what the hook reads. A modal without one has no strip.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_modal: 1]

  defp attribute(doc, selector, name) do
    doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name) |> List.first()
  end

  defp present?(doc, selector), do: not Enum.empty?(LazyHTML.query(doc, selector))

  test "a modal without a stack_key has no strip" do
    assigns = %{}

    doc =
      ~H"""
      <.alternera_modal id="m" title="Plain" on_cancel="close">
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    refute present?(doc, "#m-stack")
    refute present?(doc, "[phx-hook='ModalStack']")
  end

  test "a modal with a stack_key carries the strip and what the hook reads" do
    assigns = %{}

    doc =
      ~H"""
      <.alternera_modal
        id="m"
        title="Edit"
        on_cancel="close_editor"
        stack_key="pipeline:1"
        stack_title="Edit · one"
        stack_base="/pipelines?view=table"
      >
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert present?(doc, "#m-panel #m-stack[phx-hook='ModalStack'][phx-update='ignore']")
    assert attribute(doc, "#m-stack", "data-stack-key") == "pipeline:1"
    assert attribute(doc, "#m-stack", "data-stack-title") == "Edit · one"
    assert attribute(doc, "#m-stack", "data-stack-base") == "/pipelines?view=table"
    assert attribute(doc, "#m-stack", "data-stack-modal") == "m"
    assert attribute(doc, "#m-stack", "data-stack-cancel") == "close_editor"
    # Hidden until the hook finds more than this modal on the stack.
    assert attribute(doc, "#m-stack", "class") =~ "hidden"
  end

  test "a viewer modal names its parameter, and the key stands in for a missing title" do
    assigns = %{}

    doc =
      ~H"""
      <.alternera_modal
        id="m"
        title="Trace"
        on_cancel="close"
        stack_key="trace:abc"
        stack_param="trace"
      >
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert attribute(doc, "#m-stack", "data-stack-param") == "trace"
    assert attribute(doc, "#m-stack", "data-stack-title") == "trace:abc"
    assert attribute(doc, "#m-stack", "data-stack-base") == nil
  end

  # The panel's row: every modal is centred on its own (a phone: at the
  # bottom), a stacked one too; anchor "top" puts it at the top. Pinning a
  # stack or the Workbench (`pin`) is app.css's, from what the hooks put on
  # <html>: the row and the panel carry the attributes it matches.
  defp row(doc), do: LazyHTML.query(doc, "#m-row")

  defp row_class(doc) do
    doc |> row() |> LazyHTML.attribute("class") |> List.first() |> String.split()
  end

  test "a modal is centred on its own, stacked or not; anchor top sits at the top" do
    assigns = %{}

    render = fn modal -> modal |> rendered_to_string() |> LazyHTML.from_fragment() end

    stacked =
      render.(~H"""
      <.alternera_modal id="m" title="Stacked" stack_key="pipeline:1">
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """)

    plain =
      render.(~H"""
      <.alternera_modal id="m" title="Plain">
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """)

    anchored =
      render.(~H"""
      <.alternera_modal id="m" title="Top" anchor="top">
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """)

    for doc <- [stacked, plain] do
      assert "sm:items-center" in row_class(doc)
      refute "items-start" in row_class(doc)
      assert present?(doc, "#m-panel[data-modal-panel]")
      refute present?(doc, "#m-row[data-modal-pinned]")
    end

    assert present?(stacked, "#m-row[data-stack-row='true']")
    refute present?(plain, "#m-row[data-stack-row]")
    assert "items-start" in row_class(anchored)
  end

  test "pin marks the row for the pinned corner, and stays centred until it is set" do
    assigns = %{}

    doc =
      ~H"""
      <.alternera_modal id="m" title="Workbench" pin>
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()

    assert present?(doc, "#m-row[data-modal-pinned='true']")
    # Centred by its classes: app.css pins it only once <html> carries the
    # top (`data-modal-pin-top`).
    assert "sm:items-center" in row_class(doc)
  end

  # `float_header`: a titleless modal's controls float over the body's
  # corner instead of taking a heading row, so a body with its own heading
  # (the test and pipeline editors) starts at the top.
  test "float_header floats the close button instead of a heading row" do
    assigns = %{}

    render = fn modal -> modal |> rendered_to_string() |> LazyHTML.from_fragment() end

    floating =
      render.(~H"""
      <.alternera_modal id="m" title="" aria_label="Editor" on_cancel="close" float_header>
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """)

    row =
      render.(~H"""
      <.alternera_modal id="m" title="" aria_label="Editor" on_cancel="close">
        <:body>
          <p>Body</p>
        </:body>
      </.alternera_modal>
      """)

    assert present?(floating, "div.absolute #m-close-x")
    refute present?(floating, "div.justify-end #m-close-x")
    assert present?(row, "div.justify-end #m-close-x")
  end
end
