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
          plugin: "rewrite",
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
        %{plugin: "rewrite", outcome: :failed, summary: %{}, error: "boom"}
      ])

    assert doc |> LazyHTML.query("#steps-1[data-step-outcome='applied']") |> Enum.count() == 1
    assert text(doc, "#steps-1") =~ "1. Rewrite"
    assert text(doc, "#steps-1") =~ "/v2"
    assert text(doc, "#steps-2") =~ "2. Configuration"
    assert text(doc, "#steps-2") =~ "timeout_ms: 1000"
    assert doc |> LazyHTML.query("#steps-3[data-step-outcome='unlicensed']") |> Enum.count() == 1
    assert text(doc, "#steps-4") =~ "4. gone"
    assert text(doc, "#steps-4") =~ "is not installed"
    assert doc |> LazyHTML.query("#steps-5[data-step-outcome='failed']") |> Enum.count() == 1
    assert text(doc, "#steps-5") =~ "boom"
  end

  test "a disabled step has a grey disabled badge and a muted row, live or from JSONB" do
    doc =
      render_steps([
        %{id: "off", plugin: "rewrite", outcome: :disabled, summary: %{}},
        %{"id" => "off-too", "plugin" => "transform", "outcome" => "disabled", "summary" => %{}}
      ])

    for position <- [1, 2] do
      row = LazyHTML.query(doc, "#steps-#{position}[data-step-outcome='disabled']")
      assert Enum.count(row) == 1
      assert [class] = LazyHTML.attribute(row, "class")
      assert class =~ "opacity-60"
      assert text(doc, "#steps-#{position} span.bg-gray-100") =~ "disabled"
    end
  end

  test "a step's id heads its row before the plugin's; one recorded without shows the plugin alone" do
    doc =
      render_steps([
        %{id: "add-header", plugin: "rewrite", outcome: :applied, summary: %{}},
        %{"id" => "transform-1", "plugin" => "transform", "outcome" => "skipped"},
        %{plugin: "configuration", outcome: :applied, summary: %{}}
      ])

    assert text(doc, "#steps-1") =~ "1. add-header · Rewrite"
    assert text(doc, "#steps-1 [data-step-id]") == "add-header · "
    assert text(doc, "#steps-2") =~ "2. transform-1 · Transform"
    assert text(doc, "#steps-3") =~ "3. Configuration"
    assert doc |> LazyHTML.query("#steps-3 [data-step-id]") |> Enum.count() == 0
  end

  test "a step's description, given by step id, is a line under its label" do
    doc =
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "steps",
        steps: [
          %{id: "add-header", plugin: "rewrite", outcome: :applied, summary: %{}},
          %{"id" => "transform-1", "plugin" => "transform", "outcome" => "skipped"},
          %{plugin: "configuration", outcome: :applied, summary: %{}}
        ],
        descriptions: %{"add-header" => "Tags staging traffic", "other" => "unused"}
      )
      |> LazyHTML.from_fragment()

    assert text(doc, "#steps-1-description") =~ "Tags staging traffic"
    assert doc |> LazyHTML.query("#steps-2-description") |> Enum.count() == 0
    assert doc |> LazyHTML.query("#steps-3-description") |> Enum.count() == 0

    # Without descriptions (an execution records none), no line.
    doc = render_steps([%{id: "add-header", plugin: "rewrite", outcome: :applied, summary: %{}}])
    assert doc |> LazyHTML.query("#steps-1-description") |> Enum.count() == 0
  end

  test "entries the plugin skipped are listed under their step, with the reasons" do
    reason = ~s|rewrites[1]: rewrite_url: "ftp://x" is not an absolute http(s) URL|

    doc =
      render_steps([
        %{plugin: "rewrite", outcome: :applied, summary: %{}, skipped_entries: [reason]},
        %{"plugin" => "rewrite", "outcome" => "applied", "skipped_entries" => ["a", "b"]},
        %{plugin: "rewrite", outcome: :applied, summary: %{}}
      ])

    assert text(doc, "#steps-1-skipped") =~ "1 entry was not applied"
    assert text(doc, "#steps-1-skipped") =~ "not an absolute http(s) URL"
    assert text(doc, "#steps-2-skipped") =~ "2 entries were not applied"
    assert doc |> LazyHTML.query("#steps-3-skipped") |> Enum.count() == 0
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
          plugin: "rewrite",
          outcome: :applied,
          summary: %{},
          response: %{outcome: :applied}
        },
        %{
          "plugin" => "rewrite",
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

  test "a body phase shows the skip reason and the plugin's summary, live or read back" do
    doc =
      render_steps([
        %{
          plugin: "map",
          outcome: :skipped,
          summary: %{},
          response_body: %{outcome: :skipped, summary: %{reason: :not_json}}
        },
        %{
          "plugin" => "map",
          "outcome" => "skipped",
          "summary" => %{},
          "response_body" => %{"outcome" => "applied", "summary" => %{"items" => 1700}}
        },
        %{
          plugin: "script",
          outcome: :skipped,
          summary: %{},
          request_body: %{outcome: :applied, summary: %{time_us: 49_000}}
        },
        %{
          plugin: "transform",
          outcome: :skipped,
          summary: %{},
          request_body: %{outcome: :applied, summary: %{skipped: []}}
        }
      ])

    assert doc
           |> LazyHTML.query("#steps-1-response-body[data-body-outcome='skipped']")
           |> Enum.count() == 1

    assert text(doc, "#steps-1-response-body") =~ "(not_json)"
    assert text(doc, "#steps-2-response-body") =~ "items: 1700"
    assert text(doc, "#steps-3-request-body") =~ "time_us: 49.0 ms"
    assert doc |> LazyHTML.query("#steps-4-request-body [data-body-summary]") |> Enum.count() == 0
  end

  describe "the tree" do
    test "containers show what they did; nodes are indented by depth; On error is marked" do
      doc =
        render_steps([
          %{
            id: "by-method",
            type: :choice,
            path: "on_receive/0",
            outcome: :branched,
            branch: 1,
            summary: %{}
          },
          %{
            id: "post",
            plugin: "rewrite",
            path: "on_receive/0/branch:1/0",
            outcome: :applied,
            summary: %{}
          },
          %{
            "id" => "guard",
            "type" => "try",
            "path" => "on_receive/1",
            "outcome" => "caught",
            "caught" => %{"catch" => 0, "type" => "timeout"},
            "summary" => %{}
          },
          %{
            "id" => "slow",
            "plugin" => "script",
            "path" => "on_receive/1/try/0",
            "outcome" => "failed",
            "error_type" => "timeout",
            "error" => "took too long",
            "summary" => %{}
          },
          %{
            id: "none",
            type: :choice,
            path: "on_receive/2",
            outcome: :branched,
            branch: nil,
            summary: %{}
          },
          %{
            id: "fallback",
            type: :choice,
            path: "on_receive/3",
            outcome: :branched,
            branch: "otherwise",
            summary: %{}
          },
          %{
            id: "answer",
            plugin: "respond",
            path: "on_error/0",
            section: :on_error,
            outcome: :responded,
            summary: %{status: 503}
          }
        ])

      assert text(doc, "#steps-1") =~ "1. by-method · Choice"

      assert doc
             |> LazyHTML.query("#steps-1[data-step-outcome='branched'][data-depth='0']")
             |> Enum.count() == 1

      assert text(doc, "#steps-1-note") =~ "branch 2"
      assert doc |> LazyHTML.query("#steps-2[data-depth='1'].ml-4") |> Enum.count() == 1
      assert text(doc, "#steps-3") =~ "guard · Try"
      assert text(doc, "#steps-3-note") =~ "catch 1 caught timeout"
      assert doc |> LazyHTML.query("#steps-4[data-depth='1']") |> Enum.count() == 1
      assert text(doc, "#steps-4") =~ "timeout: took too long"
      assert text(doc, "#steps-5-note") =~ "no branch held"
      assert text(doc, "#steps-6-note") =~ "otherwise"

      assert doc
             |> LazyHTML.query("#steps-7[data-step-outcome='responded'][data-section='on_error']")
             |> Enum.count() == 1

      assert text(doc, "#steps-7") =~ "On error"
      assert text(doc, "#steps-7") =~ "status: 503"
    end

    test "a call's outcomes are nested under the calling step" do
      doc =
        render_steps([
          %{
            id: "tax",
            plugin: "call",
            path: "on_receive/0",
            outcome: :called,
            summary: %{},
            calls: [
              %{
                id: "add-tax",
                plugin: "rewrite",
                path: "on_receive/0",
                outcome: :applied,
                summary: %{}
              }
            ]
          }
        ])

      assert doc |> LazyHTML.query("#steps-1[data-step-outcome='called']") |> Enum.count() == 1

      assert doc
             |> LazyHTML.query(
               "#steps-1-calls #steps-1-calls-list-1[data-step-outcome='applied']"
             )
             |> Enum.count() == 1

      assert text(doc, "#steps-1-calls-list-1") =~ "add-tax · Rewrite"
    end
  end

  describe "execution_stop/1" do
    defp render_stop(summary) do
      render_component(&PipelineExecutionComponents.execution_stop/1,
        id: "stop",
        execution: %{id: "e1", pipeline_id: "p1", summary: summary}
      )
      |> LazyHTML.from_fragment()
    end

    test "names the answering step, the error and the pipeline whose On error ran" do
      doc =
        render_stop(%{
          "answered_by" => %{"pipeline_id" => "p2", "step_id" => "fallback"},
          "error" => %{"type" => "connection", "message" => "refused", "status" => 502},
          "handled_by" => "p2"
        })

      assert text(doc, "#stop [data-stop='answered']") =~
               "Answered by step fallback of pipeline p2"

      assert text(doc, "#stop [data-stop='error']") =~ "Error connection: refused, status 502"
      assert text(doc, "#stop [data-stop='handled']") =~ "Handled by the On error of pipeline p2"
    end

    test "says this pipeline for its own, and nothing for steps that went on" do
      doc = render_stop(%{answered_by: %{pipeline_id: "p1", step_id: "teapot"}})
      assert text(doc, "#stop") =~ "Answered by step teapot"
      refute text(doc, "#stop") =~ "of pipeline"

      assert render_stop(%{"steps" => []}) |> LazyHTML.query("#stop") |> Enum.count() == 0
    end
  end
end
