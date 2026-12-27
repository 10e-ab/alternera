defmodule AlterneraWeb.Components.AlterneraModalPlacementTest do
  @moduledoc """
  Where `alternera_modal` puts its panel (centred, at the top, pinned) and
  its controls when it has no title (`float_header`).
  """

  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import AlterneraWeb.AlterneraCoreComponents, only: [alternera_modal: 1]

  defp present?(doc, selector), do: not Enum.empty?(LazyHTML.query(doc, selector))

  # The panel's row: every modal is centred on its own (a phone: at the
  # bottom); anchor "top" puts it at the top. Pinning the Workbench (`pin`)
  # is app.css's, from what its hook puts on <html>: the row and the panel
  # carry the attributes it matches.
  defp row(doc), do: LazyHTML.query(doc, "#m-row")

  defp row_class(doc) do
    doc |> row() |> LazyHTML.attribute("class") |> List.first() |> String.split()
  end

  test "a modal is centred; anchor top sits at the top" do
    assigns = %{}

    render = fn modal -> modal |> rendered_to_string() |> LazyHTML.from_fragment() end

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

    assert "sm:items-center" in row_class(plain)
    refute "items-start" in row_class(plain)
    assert present?(plain, "#m-panel[data-modal-panel]")
    refute present?(plain, "#m-row[data-modal-pinned]")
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
