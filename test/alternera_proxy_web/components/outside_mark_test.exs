defmodule AlterneraProxyWeb.Components.OutsideMarkTest do
  @moduledoc """
  A reduction count whose steps ran work outside the BEAM carries the `!`
  (`OutsideMark`), with a title that says how much and in what; a count
  with nothing outside carries none.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.OutsideMark
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  defp render_steps(steps) do
    render_component(&PipelineExecutionComponents.step_outcomes/1, id: "steps", steps: steps)
    |> LazyHTML.from_fragment()
  end

  test "a step that ran work outside the BEAM marks its reductions" do
    doc =
      render_steps([
        %{plugin: "rewrite", outcome: :applied, summary: %{}, reductions: 400},
        %{
          plugin: "javascript",
          outcome: :applied,
          summary: %{},
          reductions: 900,
          outside_us: 2_500,
          outside: ["WebAssembly"]
        }
      ])

    assert doc |> LazyHTML.query("#steps-1-outside-beam") |> Enum.count() == 0

    [mark] = doc |> LazyHTML.query("#steps-2-outside-beam") |> Enum.to_list()
    assert LazyHTML.text(mark) =~ "!"
    [title] = LazyHTML.attribute(mark, "title")
    assert title =~ "ran outside the BEAM (WebAssembly)"
  end

  test "a record read back from JSONB marks it alike" do
    doc =
      render_steps([
        %{
          "plugin" => "camel",
          "outcome" => "applied",
          "summary" => %{},
          "reductions" => 300,
          "outside_us" => 12_000,
          "outside" => ["Camel host"]
        }
      ])

    [title] = doc |> LazyHTML.query("#steps-1-outside-beam") |> LazyHTML.attribute("title")
    assert title =~ "(Camel host)"
  end

  test "titles name the time and what ran it" do
    assert OutsideMark.title(:steps, 1_500, ["Camel host", "WebAssembly"]) =~
             "outside the BEAM (Camel host, WebAssembly)"

    assert OutsideMark.title(:step, nil, nil) =~ "ran outside the BEAM, which"
    assert OutsideMark.load_title(300, nil) =~ "per request ran outside the BEAM"
    assert OutsideMark.load_title(300, 120) =~ "child processes spent"
  end
end
