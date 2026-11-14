defmodule AlterneraProxyWeb.Components.AsyncStepRowTest do
  @moduledoc """
  An Async step's row in an execution (`PipelineExecutionComponents.step_outcomes/1`)
  links to the run it started, the exchange its summary names, unless the
  run was not recorded or ran in place (a dry run).
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  @run "019a0000-0000-7000-8000-0000000000aa"

  defp render_step(summary) do
    render_component(&PipelineExecutionComponents.step_outcomes/1,
      id: "s",
      steps: [
        %{"id" => "audit", "plugin" => "async", "outcome" => "started", "summary" => summary}
      ]
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#s-1-run")
  end

  test "links to the run's exchange" do
    link = render_step(%{"inline" => true, "exchange_id" => @run})
    assert ["/search?exchange_id=" <> @run] = LazyHTML.attribute(link, "href")
  end

  test "no link for a run not recorded, nor for one run in place" do
    assert render_step(%{"inline" => true, "exchange_id" => @run, "recorded" => false})
           |> Enum.empty?()

    assert render_step(%{"inline" => true, "exchange_id" => @run, "dry_run" => true})
           |> Enum.empty?()
  end
end
