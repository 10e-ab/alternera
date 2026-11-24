defmodule AlterneraProxyWeb.Components.BodyDisplayFindTest do
  @moduledoc """
  A text body's header carries a find box over the body's pane (the
  `EditorFind` hook in its text mode, which searches the rendered text);
  a body with no text has none.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.AlterneraDetailsView

  defp render_body(attrs) do
    record =
      Map.merge(
        %{
          id: "01a10000-0000-7000-8000-0000000000f3",
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"},
          response_body_size: 12,
          response_is_truncated: false
        },
        attrs
      )

    render_component(&AlterneraDetailsView.body_display/1,
      record: record,
      body_type: "response",
      id: "response-body-x"
    )
  end

  test "a text body gets a find box over its pane" do
    html =
      render_body(%{response_storage_type: :inline_text, response_text_body: ~s({"id": 1})})

    body_id = "body-response-01a10000-0000-7000-8000-0000000000f3"
    doc = LazyHTML.from_fragment(html)

    assert [box] = doc |> LazyHTML.query("##{body_id}-find") |> Enum.to_list()
    assert LazyHTML.attribute(box, "phx-hook") == ["EditorFind"]
    assert LazyHTML.attribute(box, "phx-update") == ["ignore"]
    assert LazyHTML.attribute(box, "data-mode") == ["text"]
    assert LazyHTML.attribute(box, "data-target-id") == [body_id]
    assert doc |> LazyHTML.query("pre##{body_id}") |> Enum.count() == 1
    assert doc |> LazyHTML.query("input[placeholder='Find in body']") |> Enum.count() == 1
  end

  test "an empty body has no find box" do
    html =
      render_body(%{response_storage_type: nil, response_text_body: nil, response_body_size: 0})

    refute html =~ ~s(phx-hook="EditorFind")
  end
end
