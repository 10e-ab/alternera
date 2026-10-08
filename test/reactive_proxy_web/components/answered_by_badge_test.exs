defmodule ReactiveProxyWeb.Components.AnsweredByBadgeTest do
  @moduledoc """
  The monitor's HTTP exchange list badges an exchange a pipeline answered
  itself (`answered_by` is `"pipeline"`, a Respond step) in its Pipelines
  column: "Answered by pipeline". Nothing for any other exchange.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias ReactiveProxyWeb.Components.HttpExchangeComponents

  defp render_badge(answered_by) do
    render_component(&HttpExchangeComponents.answered_by_badge/1,
      answered_by: answered_by,
      exchange_id: "e1"
    )
    |> LazyHTML.from_fragment()
  end

  test "a pipeline's answer is badged" do
    doc = render_badge("pipeline")

    assert doc |> LazyHTML.query("#answered-by-e1[data-answered-by='pipeline']") |> Enum.count() ==
             1

    assert doc |> LazyHTML.query("#answered-by-e1") |> LazyHTML.text() =~ "Answered by pipeline"
  end

  test "any other exchange has no badge" do
    for answered_by <- [nil, "", "mock"] do
      assert render_badge(answered_by) |> LazyHTML.query("[data-answered-by]") |> Enum.count() ==
               0
    end
  end
end
