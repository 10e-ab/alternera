defmodule AlterneraProxyWeb.Components.BeforeAfterLargeJsonTest do
  @moduledoc """
  `BeforeAfterComponents.body_change/1` on JSON bodies over 256 KB: the
  diff compares the first lines of each (as many as `ResponseDiffer` diffs
  line by line), pretty-printed without decoding the whole body, and says
  so; the full-body panes format only the start
  they show. Both keep the body's own key order.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.BeforeAfterComponents

  defp items(n),
    do:
      for(
        i <- 1..n,
        do: %{"id" => i, "name" => "Customer #{i}", "notes" => String.duplicate("n", 100)}
      )

  # `zz` first: a re-encode through a map would sort it last.
  defp body(items), do: ~s({"zz":1,"items":) <> Jason.encode!(items) <> "}"

  defp render(before, after_body) do
    render_component(&BeforeAfterComponents.body_change/1,
      id: "body",
      side: :response,
      label: "Response body",
      body: %{before: before, after: after_body, content_type: "application/json"}
    )
    |> LazyHTML.from_fragment()
  end

  test "a change near the start shows in a diff of the first lines, with a note" do
    list = items(3000)
    before = body(list)
    after_body = body([%{"id" => 1, "name" => "Renamed", "notes" => "n"} | tl(list)])
    assert byte_size(before) > 262_144

    doc = render(before, after_body)
    diff = doc |> LazyHTML.query("#body-diff") |> LazyHTML.text()

    assert diff =~ "Renamed"
    assert doc |> LazyHTML.query("#body-diff-prefix") |> LazyHTML.text() =~ "first 4999 lines"
  end

  # Decoding and re-encoding both bodies took ~400 ms, which is why only a
  # prefix is formatted. This used to be a wall-clock bound, which a loaded
  # CI runner broke while the code was fine (447 ms there against ~30 ms
  # locally); a tail that is not JSON proves the same thing on any machine,
  # because only a whole-body decode would ever read it.
  test "the diff never decodes the whole body: a tail that is not JSON does not matter" do
    list = items(3000)
    tail = ~s(,"cut off mid-record)
    before = body(list) <> tail
    after_body = body([%{"id" => 1, "name" => "Renamed", "notes" => "n"} | tl(list)]) <> tail
    assert {:error, _} = Jason.decode(before)

    doc = render(before, after_body)

    assert doc |> LazyHTML.query("#body-diff") |> LazyHTML.text() =~ "Renamed"
    assert doc |> LazyHTML.query("#body-diff-prefix") |> LazyHTML.text() =~ "first 4999 lines"
  end

  test "the full-body panes show the start pretty-printed, in the body's own key order" do
    before = body(items(3000))
    doc = render(before, before <> " ")
    pane = doc |> LazyHTML.query("#body-before") |> LazyHTML.text()

    assert pane =~ ~s("zz": 1)
    assert :binary.match(pane, ~s("zz")) < :binary.match(pane, ~s("items"))
  end

  test "a change past the first lines shows a note instead of an unchanged diff" do
    list = items(3000)
    before = body(list)

    after_body =
      body(List.replace_at(list, 2999, %{"id" => 2999, "name" => "Last", "notes" => "n"}))

    doc = render(before, after_body)

    assert doc |> LazyHTML.query("#body-diff-past-prefix") |> LazyHTML.text() =~
             "past the first 4999 lines"

    assert doc |> LazyHTML.query("#body-diff") |> Enum.empty?()
    assert doc |> LazyHTML.query("#body[data-changed='true']") |> Enum.count() == 1
  end

  test "a small JSON body is diffed whole, without the note" do
    doc = render(~s({"a":1}), ~s({"a":2}))
    assert doc |> LazyHTML.query("#body-diff-prefix") |> Enum.empty?()
  end
end
