defmodule ReactiveProxyWeb.Components.PipelineStepOutcomesTest do
  @moduledoc """
  `PipelineExecutionComponents.step_outcomes/1` lists a pipeline's steps
  with their outcomes and what each plugin recorded, from a live record
  (atom keys) and from one read back from JSONB (string keys); and the
  exchange views read `:no_host_rules` and `:no_host_pipelines` alike.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias ReactiveProxyWeb.Components.HttpExchangeComponents
  alias ReactiveProxyWeb.Components.PipelineExecutionComponents

  defp render_steps(steps) do
    render_component(&PipelineExecutionComponents.step_outcomes/1, id: "steps", steps: steps)
    |> LazyHTML.from_fragment()
  end

  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  test "a live record: plugin names, outcomes, summaries and errors" do
    doc =
      render_steps([
        %{
          plugin: "request_transform",
          outcome: :applied,
          summary: %{transformations: [%{"type" => "rewrite", "new_path" => "/v2"}]}
        },
        %{plugin: "configuration", outcome: :applied, summary: %{overrides: %{timeout_ms: 1000}}},
        %{plugin: "configuration", outcome: :unlicensed, summary: %{}},
        %{
          plugin: "gone",
          outcome: :unavailable,
          summary: %{},
          error: "plugin \"gone\" is not installed"
        },
        %{plugin: "request_transform", outcome: :failed, summary: %{}, error: "boom"}
      ])

    assert doc |> LazyHTML.query("#steps-1[data-step-outcome='applied']") |> Enum.count() == 1
    assert text(doc, "#steps-1") =~ "1. Request Transform"
    assert text(doc, "#steps-1") =~ "/v2"
    assert text(doc, "#steps-2") =~ "2. Configuration"
    assert text(doc, "#steps-2") =~ "timeout_ms: 1000"
    assert doc |> LazyHTML.query("#steps-3[data-step-outcome='unlicensed']") |> Enum.count() == 1
    assert text(doc, "#steps-4") =~ "4. gone"
    assert text(doc, "#steps-4") =~ "is not installed"
    assert doc |> LazyHTML.query("#steps-5[data-step-outcome='failed']") |> Enum.count() == 1
    assert text(doc, "#steps-5") =~ "boom"
  end

  test "a record read back from JSONB renders the same" do
    doc =
      render_steps([
        %{
          "plugin" => "configuration",
          "outcome" => "applied",
          "summary" => %{"overrides" => %{"retry_policy" => "safe"}}
        }
      ])

    assert doc |> LazyHTML.query("#steps-1[data-step-outcome='applied']") |> Enum.count() == 1
    assert text(doc, "#steps-1") =~ "Configuration"
    assert text(doc, "#steps-1") =~ "retry_policy: safe"
  end

  test "both no-host evaluation modes read as one" do
    assert HttpExchangeComponents.normalize_pipeline_mode(:no_host_rules) == :no_host_pipelines
    assert HttpExchangeComponents.normalize_pipeline_mode("no_host_rules") == :no_host_pipelines

    assert HttpExchangeComponents.normalize_pipeline_mode(:no_host_pipelines) ==
             :no_host_pipelines

    assert HttpExchangeComponents.normalize_pipeline_mode("compiled") == :compiled

    assert HttpExchangeComponents.pipeline_mode_label(:no_host_rules) ==
             HttpExchangeComponents.pipeline_mode_label(:no_host_pipelines)
  end

  test "a step's response outcome shows on a line of its own, live or read back" do
    doc =
      render_steps([
        %{
          plugin: "response_transform",
          outcome: :applied,
          summary: %{},
          response: %{outcome: :applied}
        },
        %{
          "plugin" => "response_transform",
          "outcome" => "applied",
          "summary" => %{},
          "response" => %{"outcome" => "failed", "error" => "boom"}
        },
        %{plugin: "configuration", outcome: :applied, summary: %{}}
      ])

    assert doc
           |> LazyHTML.query("#steps-1-response[data-response-outcome='applied']")
           |> Enum.count() == 1

    assert doc
           |> LazyHTML.query("#steps-2-response[data-response-outcome='failed']")
           |> Enum.count() == 1

    assert text(doc, "#steps-2-response") =~ "boom"
    assert doc |> LazyHTML.query("#steps-3-response") |> Enum.count() == 0
  end
end
