defmodule AlterneraWeb.Components.PipelineStepOutcomesTest do
  @moduledoc """
  `PipelineExecutionComponents.step_outcomes/1` lists a pipeline's steps
  with their outcomes and what each plugin recorded, from a live record
  (atom keys) and from one read back from JSONB (string keys); and the
  exchange views read `:no_host_rules` and `:no_host_pipelines` alike.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.Components.PipelineExecutionComponents

  defp render_steps(steps) do
    render_component(&PipelineExecutionComponents.step_outcomes/1, id: "steps", steps: steps)
    |> LazyHTML.from_fragment()
  end

  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  # The editor's preview: a called pipeline's step that reaches outside
  # says what its dry run used, as the previewed pipeline's own do.
  test "a called pipeline's step shows what its dry run used, in the preview only" do
    steps = [
      %{
        id: "get",
        plugin: "call",
        outcome: :called,
        summary: %{},
        calls: [
          %{
            id: "fetch",
            plugin: "request",
            outcome: :applied,
            summary: %{saved_output: %{source: "recorded", stale?: false, status: 200}}
          }
        ]
      }
    ]

    preview =
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "steps",
        steps: steps,
        called_states: true
      )
      |> LazyHTML.from_fragment()

    badge = LazyHTML.query(preview, "#steps-1-calls-list-1-state-badge[data-state='recorded']")
    assert LazyHTML.text(badge) =~ "Using recorded call"

    assert render_steps(steps) |> LazyHTML.query("[id$='-state-badge']") |> Enum.count() == 0
  end

  test "a live record: plugin names, outcomes, summaries and errors" do
    doc =
      render_steps([
        %{
          plugin: "rewrite",
          outcome: :applied,
          summary: %{transformations: [%{"type" => "rewrite", "new_path" => "/v2"}]}
        },
        %{plugin: "configuration", outcome: :applied, summary: %{overrides: %{timeout_ms: 1000}}},
        %{plugin: "configuration", outcome: :skipped, summary: %{}},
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
    assert doc |> LazyHTML.query("#steps-3[data-step-outcome='skipped']") |> Enum.count() == 1
    assert text(doc, "#steps-4") =~ "4. gone"
    assert text(doc, "#steps-4") =~ "is not installed"
    assert doc |> LazyHTML.query("#steps-5[data-step-outcome='failed']") |> Enum.count() == 1
    assert text(doc, "#steps-5") =~ "boom"
  end

  test "a step that failed with body transformations off links to the tenant's settings" do
    steps = [
      %{
        "plugin" => "script",
        "outcome" => "failed",
        "error_type" => "body_unavailable",
        "error" => "body transformations are off for this tenant"
      },
      %{
        plugin: "transform",
        outcome: :failed,
        error_type: :body_unavailable,
        error: "the body is not available"
      }
    ]

    doc =
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "steps",
        steps: steps,
        settings_tenant_id: "t-1"
      )
      |> LazyHTML.from_fragment()

    assert [href] =
             doc
             |> LazyHTML.query("a[id$=body-transformations-settings]")
             |> LazyHTML.attribute("href")

    assert href == "/tenants/t-1?tenants_tab=settings"

    assert steps |> render_steps() |> LazyHTML.query("a") |> Enum.empty?()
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

  test "a Transform step's skipped body actions read as action and reason" do
    doc =
      render_steps([
        %{
          plugin: "transform",
          outcome: :applied,
          summary: %{skipped: [%{action: "json_rename", reason: "field a not found"}]}
        },
        %{
          "plugin" => "transform",
          "outcome" => "applied",
          "summary" => %{"skipped" => [%{"action" => "append", "reason" => "not JSON"}]}
        }
      ])

    assert text(doc, "#steps-1") =~ "skipped: json_rename (field a not found)"
    assert text(doc, "#steps-2") =~ "skipped: append (not JSON)"
    refute text(doc, "#steps") =~ "%{"
  end

  test "a record read back from JSONB renders the same" do
    doc =
      render_steps([
        %{
          "plugin" => "configuration",
          "outcome" => "applied",
          "summary" => %{
            "overrides" => %{
              "retry_policy" => "safe",
              "record_exchange" => false,
              "redact_headers" => ["x-api-key", "x-token"]
            }
          }
        }
      ])

    assert doc |> LazyHTML.query("#steps-1[data-step-outcome='applied']") |> Enum.count() == 1
    assert text(doc, "#steps-1") =~ "Configuration"
    assert text(doc, "#steps-1") =~ "retry_policy: safe"
    assert text(doc, "#steps-1") =~ "record_exchange: false"
    assert text(doc, "#steps-1") =~ "redact_headers: x-api-key, x-token"
  end

  test "a Configuration step's plugin settings render one value each" do
    doc =
      render_steps([
        %{
          "plugin" => "configuration",
          "outcome" => "applied",
          "summary" => %{
            "overrides" => %{
              "plugin_settings" => %{
                "fail" => %{"message" => "Teapot", "status" => 418},
                "respond" => %{"headers" => %{"x-a" => "1"}}
              }
            }
          }
        }
      ])

    assert text(doc, "#steps-1") =~
             "plugin_settings: fail.message = Teapot, fail.status = 418, respond.headers.x-a = 1"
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

  test "a request the API's access check refused reads as that, also read back as JSON" do
    assert HttpExchangeComponents.normalize_pipeline_mode("api_access") == :api_access

    assert HttpExchangeComponents.pipeline_mode_label(:api_access) == "Refused by API access"
    assert HttpExchangeComponents.pipeline_mode_label("api_access") == "Refused by API access"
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
    assert text(doc, "#steps-3-request-body") =~ "time_us: 49 ms"
    assert doc |> LazyHTML.query("#steps-4-request-body [data-body-summary]") |> Enum.count() == 0
  end

  describe "each step's own time" do
    test "a head-phase entry shows its time_us, live or from JSONB" do
      doc =
        render_steps([
          %{plugin: "rewrite", phase: :request, outcome: :applied, summary: %{}, time_us: 12},
          %{
            "plugin" => "rewrite",
            "phase" => "request",
            "outcome" => "applied",
            "summary" => %{},
            "time_us" => 2_900,
            "response" => %{"outcome" => "applied", "time_us" => 7}
          }
        ])

      assert String.trim(text(doc, "#steps-1-time")) == "12 µs"
      assert String.trim(text(doc, "#steps-2-time")) == "2.9 ms"

      assert doc |> LazyHTML.query("#steps-2-time") |> LazyHTML.attribute("title") ==
               ["This step's own time on the request head"]

      assert text(doc, "#steps-2-response [data-step-time]") =~ "7 µs"
    end

    test "an entry recorded before steps were timed shows none" do
      doc = render_steps([%{plugin: "rewrite", outcome: :applied, summary: %{}}])

      assert doc |> LazyHTML.query("#steps-1-time") |> Enum.count() == 0
      assert doc |> LazyHTML.query("[data-step-time]") |> Enum.count() == 0
    end

    test "a Call step's 0 is not shown; its callees show theirs" do
      doc =
        render_steps([
          %{
            plugin: "call",
            phase: :request,
            outcome: :called,
            summary: %{},
            time_us: 0,
            calls: [%{plugin: "rewrite", phase: :request, outcome: :applied, time_us: 40}]
          }
        ])

      assert doc |> LazyHTML.query("#steps-1-time") |> Enum.count() == 0
      assert String.trim(text(doc, "#steps-1-calls-list-1-time")) == "40 µs"
    end

    test "a Script's summary time_us gives way to the step's own time" do
      doc =
        render_steps([
          %{
            plugin: "script",
            phase: :request,
            outcome: :applied,
            summary: %{time_us: 5},
            time_us: 9,
            request_body: %{outcome: :applied, summary: %{time_us: 49_000}, time_us: 51_000}
          }
        ])

      assert String.trim(text(doc, "#steps-1-time")) == "9 µs"
      refute text(doc, "#steps-1") =~ "time_us"
      assert String.trim(text(doc, "#steps-1-request-body [data-step-time]")) == "51 ms"

      assert doc |> LazyHTML.query("#steps-1-request-body [data-body-summary]") |> Enum.count() ==
               0
    end
  end

  describe "each step's peak memory" do
    test "a body phase shows the most its process reached against its limit, live or from JSONB" do
      doc =
        render_steps([
          %{
            plugin: "transform",
            phase: :request,
            outcome: :applied,
            summary: %{},
            request_body: %{
              outcome: :applied,
              summary: %{},
              memory_peak_bytes: 41 * 1_048_576,
              memory_limit_bytes: 128 * 1_048_576
            }
          },
          %{
            "plugin" => "request",
            "phase" => "request",
            "outcome" => "applied",
            "summary" => %{},
            "memory_peak_bytes" => 3 * 1_048_576
          }
        ])

      assert String.trim(text(doc, "#steps-1-request-body [data-step-memory]")) ==
               "peak 41.0 MB (limit 128.0 MB)"

      assert [title] =
               doc
               |> LazyHTML.query("#steps-1-request-body [data-step-memory]")
               |> LazyHTML.attribute("title")

      assert title =~ "on the request body, 32% of its limit"

      # A step with no heap limit (a Request) shows its peak alone.
      assert String.trim(text(doc, "#steps-2 [data-step-memory]")) == "peak 3.0 MB"
    end

    test "a step shows what it reserved and how long it waited for it" do
      doc =
        render_steps([
          %{
            "plugin" => "script",
            "phase" => "request",
            "outcome" => "applied",
            "summary" => %{},
            "memory_peak_bytes" => 41 * 1_048_576,
            "memory_factor" => 6,
            "memory_claim_bytes" => 60 * 1_048_576,
            "memory_claim_wait_ms" => 1_250
          },
          %{
            "plugin" => "transform",
            "phase" => "request",
            "outcome" => "applied",
            "summary" => %{},
            "memory_factor" => 8,
            "memory_claim_bytes" => 8 * 1_048_576
          }
        ])

      assert String.trim(text(doc, "#steps-1 [data-step-reserved]")) ==
               "reserved 6× 60.0 MB, waited 1.3 s"

      # Reserved with no process of its own to meter: the reservation alone.
      assert String.trim(text(doc, "#steps-2 [data-step-reserved]")) == "reserved 8× 8.0 MB"
      assert doc |> LazyHTML.query("#steps-2 [data-step-memory]") |> Enum.count() == 0
    end

    test "a fixed reservation shows as an amount, with the largest record" do
      doc =
        render_steps([
          %{
            plugin: "script",
            phase: :response_body,
            outcome: :applied,
            summary: %{},
            memory_factor: 1,
            memory_claim_bytes: 9 * 1_048_576,
            largest_record_bytes: 2_048
          }
        ])

      assert String.trim(text(doc, "#steps-1 [data-step-reserved]")) ==
               "reserved 9.0 MB, largest record 2.0 KB"
    end

    test "a step that ran in the exchange's process shows none" do
      doc = render_steps([%{plugin: "rewrite", outcome: :applied, summary: %{}, time_us: 3}])
      assert doc |> LazyHTML.query("[data-step-memory]") |> Enum.count() == 0
    end
  end

  describe "each step's reductions" do
    test "a head-phase entry and its later phases show theirs, live or from JSONB" do
      doc =
        render_steps([
          %{plugin: "rewrite", phase: :request, outcome: :applied, summary: %{}, reductions: 842},
          %{
            "plugin" => "script",
            "phase" => "request",
            "outcome" => "applied",
            "summary" => %{},
            "reductions" => 12_345,
            "response" => %{"outcome" => "applied", "reductions" => 1_240_000},
            "response_body" => %{"outcome" => "applied", "summary" => %{}, "reductions" => 77}
          }
        ])

      assert String.trim(text(doc, "#steps-1-reductions")) == "842 red"
      assert String.trim(text(doc, "#steps-2-reductions")) == "12.3k red"

      assert [title] = doc |> LazyHTML.query("#steps-2-reductions") |> LazyHTML.attribute("title")
      assert title =~ "on the request head: 12,345"

      assert String.trim(text(doc, "#steps-2-response [data-step-reductions]")) == "1.24M red"

      assert String.trim(text(doc, "#steps-2-response-body [data-step-reductions]")) ==
               "77 red"
    end

    test "an entry recorded before steps counted them shows none" do
      doc = render_steps([%{plugin: "rewrite", outcome: :applied, summary: %{}, time_us: 3}])
      assert doc |> LazyHTML.query("[data-step-reductions]") |> Enum.count() == 0
    end

    test "a Call step's 0 is not shown; its callees show theirs" do
      doc =
        render_steps([
          %{
            plugin: "call",
            phase: :request,
            outcome: :called,
            summary: %{},
            reductions: 0,
            calls: [%{plugin: "rewrite", phase: :request, outcome: :applied, reductions: 400}]
          }
        ])

      assert doc |> LazyHTML.query("#steps-1-reductions") |> Enum.count() == 0
      assert String.trim(text(doc, "#steps-1-calls-list-1-reductions")) == "400 red"
    end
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
            branch_name: "POST requests",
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

      assert text(doc, "#steps-1-note") =~ "branch 2 · POST requests"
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
      assert text(doc, "#stop [data-stop='handled']") =~ "Answered by the On error of pipeline p2"
    end

    test "says this pipeline for its own, and nothing for steps that went on" do
      doc = render_stop(%{answered_by: %{pipeline_id: "p1", step_id: "teapot"}})
      assert text(doc, "#stop") =~ "Answered by step teapot"
      refute text(doc, "#stop") =~ "of pipeline"

      assert render_stop(%{"steps" => []}) |> LazyHTML.query("#stop") |> Enum.count() == 0
    end
  end

  describe "variables" do
    defp render_vars(vars) do
      render_steps([%{plugin: "transform", outcome: :applied, summary: %{}, vars: vars}])
    end

    test "a JSON object folds under its name, kind and size, pretty-printed in its key order" do
      body = ~s({"zeta":1,"alpha":{"b":[1,2],"a":"x"}})
      doc = render_vars(%{"google_body" => body, "n" => 3})

      folded = LazyHTML.query(doc, "#steps-1-vars details[data-var='google_body']")
      assert Enum.count(folded) == 1
      assert LazyHTML.attribute(folded, "data-var-kind") == ["JSON"]
      summary = text(doc, "#steps-1-vars [data-var='google_body'] summary")
      assert summary =~ "google_body"
      assert summary =~ "JSON"
      assert summary =~ "#{byte_size(body)} B"

      pretty = text(doc, "#steps-1-vars [data-var='google_body'] pre")

      assert pretty ==
               ~s({\n  "zeta": 1,\n  "alpha": {\n    "b": [\n      1,\n      2\n    ],\n    "a": "x"\n  }\n})

      # A scalar beside it stays one inline run.
      assert doc |> LazyHTML.query("#steps-1-vars span[data-var='n']") |> LazyHTML.text() =~
               "n = 3"
    end

    test "a value recorded as a map or list folds as JSON too" do
      doc = render_vars(%{"ids" => [1, 2], "user" => %{"name" => "ann"}})

      for name <- ["ids", "user"] do
        assert doc
               |> LazyHTML.query(
                 "#steps-1-vars details[data-var='#{name}'][data-var-kind='JSON']"
               )
               |> Enum.count() == 1
      end

      assert text(doc, "#steps-1-vars [data-var='user'] pre") =~ ~s("name": "ann")
    end

    test "an XML string folds as XML, pretty-printed" do
      doc = render_vars(%{"soap" => "  <root><item>value</item></root>"})

      folded = LazyHTML.query(doc, "#steps-1-vars details[data-var='soap']")
      assert LazyHTML.attribute(folded, "data-var-kind") == ["XML"]
      assert text(doc, "#steps-1-vars [data-var='soap'] summary") =~ "XML"

      assert String.trim_trailing(text(doc, "#steps-1-vars [data-var='soap'] pre")) ==
               "<root>\n  <item>value</item>\n</root>"
    end

    test "a folded value unfolds into the monitor's body viewer" do
      doc = render_vars(%{"user" => ~s({"name":"ann"})})

      # `body_pane/1`: the viewer's container and its BodyDisplay pre,
      # with ids of this row.
      assert doc |> LazyHTML.query("#steps-1-vars-0-body-container") |> Enum.count() == 1
      pre = LazyHTML.query(doc, "#steps-1-vars-0-body")
      assert LazyHTML.attribute(pre, "phx-hook") == ["BodyDisplay"]
      assert LazyHTML.attribute(pre, "data-is-json") == ["true"]
    end

    test "plain text, a JSON scalar, invalid JSON and non-XML stay inline" do
      doc =
        render_vars(%{
          "plain" => "hello world",
          "quoted" => ~s("just a string"),
          "broken" => ~s({"a":),
          "angle" => "<not xml"
        })

      assert doc |> LazyHTML.query("#steps-1-vars details") |> Enum.count() == 0

      for {name, shown} <- [
            {"plain", "plain = hello world"},
            {"quoted", ~s(quoted = "just a string")},
            {"broken", ~s(broken = {"a":)},
            {"angle", "angle = <not xml"}
          ] do
        assert text(doc, "#steps-1-vars span[data-var='#{name}']") == shown
      end

      # Short, so no Show more.
      assert doc |> LazyHTML.query("#steps-1-vars [data-show-more]") |> Enum.count() == 0
    end

    test "a cut value that starts as JSON or XML folds into the viewer, with what was kept" do
      json = %{"$cut" => true, "bytes" => 284_421, "head" => ~s({"items":[1,2,{"a":"b)}
      xml = %{"$cut" => true, "bytes" => 90_000, "head" => "<root><item>v</item><it"}
      text = %{"$cut" => true, "bytes" => 90_000, "head" => String.duplicate("x", 400)}

      doc = render_vars(%{"body" => json, "soap" => xml, "plain" => text})

      folded = LazyHTML.query(doc, "#steps-1-vars details[data-var='body']")
      assert LazyHTML.attribute(folded, "data-var-kind") == ["JSON"]
      assert text(doc, "#steps-1-vars [data-var='body'] summary") =~ "cut"
      assert text(doc, "#steps-1-vars [data-var='body'] pre") =~ ~s("items")
      refute text(doc, "#steps-1-vars [data-var='body'] pre") =~ "(cut,"
      assert text(doc, "#steps-1-vars [data-var='body'] [data-cut-note]") =~ "kept the first"

      soap = LazyHTML.query(doc, "#steps-1-vars details[data-var='soap']")
      assert LazyHTML.attribute(soap, "data-var-kind") == ["XML"]

      # Cut text that is neither stays inline, by its start.
      plain = LazyHTML.query(doc, "#steps-1-vars details[data-var='plain'][data-capped]")
      assert Enum.count(plain) == 1
    end

    test "a long inline value shows its start, with Show more and the whole text under it" do
      long = String.duplicate("abcdefghij", 60)
      doc = render_vars(%{"token" => long, "n" => 3})

      capped = LazyHTML.query(doc, "#steps-1-vars details[data-var='token'][data-capped]")
      assert Enum.count(capped) == 1

      summary = text(doc, "#steps-1-vars [data-var='token'] summary")
      assert summary =~ "token = " <> String.slice(long, 0, 300) <> "…"
      refute summary =~ String.slice(long, 0, 301)
      assert summary =~ "Show more"
      assert summary =~ "Show less"
      assert text(doc, "#steps-1-vars [data-var='token'] [id$='-full']") == long

      # The short one beside it is as it was.
      assert text(doc, "#steps-1-vars span[data-var='n']") == "n = 3"
    end
  end

  describe "summary values" do
    test "a Request step's calls read as one line each, not Elixir terms" do
      url =
        "https://erp.example.test/main/erpapplications/projection/v1/" <>
          String.duplicate("PartHandling.svc/", 20)

      doc =
        render_steps([
          %{
            "plugin" => "request",
            "outcome" => "applied",
            "summary" => %{
              "calls" => [
                %{
                  "attempt" => 1,
                  "exchange_id" => "01a1-ex",
                  "method" => "GET",
                  "status" => 200,
                  "time_ms" => 338,
                  "time_us" => 338_197,
                  "url" => url
                },
                %{"attempt" => 2, "method" => "GET", "status" => nil, "url" => url}
              ],
              "attempts" => 2
            }
          }
        ])

      summary = text(doc, "#steps-1-summary")
      refute summary =~ "%{"
      refute summary =~ "=>"

      first = text(doc, "#steps-1-summary [data-call='1']")
      assert first =~ "GET"
      assert first =~ url
      assert first =~ "200"
      assert first =~ "338 ms"

      link = LazyHTML.query(doc, "#steps-1-summary [data-call='1'] a")
      assert LazyHTML.attribute(link, "href") == ["/search?exchange_id=01a1-ex"]

      assert text(doc, "#steps-1-summary [data-call='2']") =~ "no response"
      assert doc |> LazyHTML.query("#steps-1-summary [data-call='2'] a") |> Enum.count() == 0

      # A scalar beside it is unchanged.
      assert text(doc, "#steps-1-summary [data-summary='attempts']") =~ "attempts: 2"
    end

    test "a plugin host step's trace is one line per step, the failed one's exception beside it" do
      doc =
        render_steps([
          %{
            plugin: "camel",
            outcome: :failed,
            summary: %{
              "exception" => "java.lang.NumberFormatException",
              "trace" => [
                %{"route" => "number", "step" => "text", "label" => "setBody[simple]", "ms" => 2},
                %{
                  "route" => "number",
                  "step" => "parse",
                  "label" => "bean[java.lang.Integer]",
                  "ms" => 0
                }
              ]
            }
          }
        ])

      [_trace] =
        doc |> LazyHTML.query("#steps-1-summary [data-summary='trace'] ol") |> Enum.to_list()

      first = text(doc, "#steps-1-summary [data-summary='trace'] li:nth-child(1)")
      assert first =~ "number ›"
      assert first =~ "text"
      assert first =~ "setBody[simple]"
      assert first =~ "2 ms"
      assert text(doc, "#steps-1-summary [data-summary='trace'] li:nth-child(2)") =~ "parse"
      refute text(doc, "#steps-1-summary [data-summary='trace']") =~ "{"

      assert text(doc, "#steps-1-summary [data-summary='exception']") =~
               "java.lang.NumberFormatException"
    end

    test "a long trace label shows its start and unfolds whole, the time before it" do
      sql = "to[sql:SELECT " <> String.duplicate("v.Column, ", 40) <> "FROM t]"

      doc =
        render_steps([
          %{
            plugin: "camel",
            outcome: :applied,
            summary: %{
              "trace" => [
                %{"route" => "main", "step" => "toD15", "label" => sql, "ms" => 24},
                %{"route" => "main", "step" => "log1", "label" => "log[short]", "ms" => 0}
              ]
            }
          }
        ])

      id = "#steps-1-summary [data-summary='trace'] ol"
      [list] = doc |> LazyHTML.query(id) |> Enum.to_list()
      [ol_id] = LazyHTML.attribute(list, "id")

      assert text(doc, "##{ol_id}-0") =~ "24 ms"
      assert text(doc, "##{ol_id}-0-label summary") =~ String.slice(sql, 0, 120) <> "…"
      assert text(doc, "##{ol_id}-0-label-full") == sql
      assert doc |> LazyHTML.query("##{ol_id}-1-label") |> Enum.to_list() == []
      assert text(doc, "##{ol_id}-1") =~ "log[short]"
    end

    test "a map summary value is JSON, a long one folded into the viewer" do
      doc =
        render_steps([
          %{
            plugin: "script",
            outcome: :applied,
            summary: %{
              small: %{"a" => 1},
              big: %{"items" => Enum.to_list(1..200)}
            }
          }
        ])

      small = text(doc, "#steps-1-summary [data-summary='small']")
      assert small =~ ~s(small: {"a":1})
      refute small =~ "%{"

      assert doc
             |> LazyHTML.query(
               "#steps-1-summary [data-summary='big'] details pre[phx-hook='BodyDisplay']"
             )
             |> Enum.count() == 1
    end
  end

  test "a Rewrite's headers list its set ones, with what it adds, modifies and removes" do
    doc =
      render_steps([
        %{
          plugin: "rewrite",
          outcome: :applied,
          summary: %{
            rewrites: [
              %{
                "type" => "headers",
                "set" => %{"client-request-id" => "c-1"},
                "add" => %{"x-added" => "a"},
                "remove" => ["server"]
              }
            ]
          }
        }
      ])

    shown = text(doc, "#steps-1")
    assert shown =~ "= Set:"
    assert shown =~ "client-request-id: c-1"
    assert shown =~ "x-added: a"
    assert shown =~ "server"
  end
end
