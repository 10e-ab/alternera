defmodule AlterneraProxyWeb.Components.PipelineExecutionsModalChangesTest do
  @moduledoc """
  The Pipeline Executions modal (`pipeline_executions_modal_body/1`): its
  Changes view (`ExchangeChanges`) built from what an exchange recorded —
  a request header a pipeline added, a response body a pipeline rewrote,
  the net effect of several pipelines, data that was not kept — and each
  step's badge covering every phase the step ran in.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.ExchangeChanges
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  defp exchange(attrs \\ %{}) do
    Map.merge(
      %{
        id: "01a10000-0000-7000-8000-000000000001",
        tenant_id: nil,
        method: "GET",
        url: "http://httpbin.org/anything",
        request_headers: %{"accept" => "*/*", "user-agent" => "curl/8"},
        original_request: nil,
        request_storage_type: nil,
        request_body_size: 0,
        status_code: 200,
        response_headers: %{"content-type" => "application/json", "server" => "gunicorn"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"ok": true, "n": 1}),
        response_body_size: 20,
        response_content_type: "application/json",
        response_is_truncated: false,
        response_body_decompressed: false,
        rewritten_bodies: nil
      },
      attrs
    )
  end

  defp execution(id, steps, summary \\ %{}) do
    %{
      id: id,
      pipeline: nil,
      pipeline_id: nil,
      exchange_id: "01a10000-0000-7000-8000-000000000001",
      request_id: nil,
      method: "GET",
      original_url: "http://httpbin.org/anything",
      transformed_url: "http://httpbin.org/anything",
      conditions_matched: true,
      success: true,
      error_message: nil,
      execution_time_us: 100,
      inserted_at: ~U[2026-10-05 12:00:00Z],
      summary: Map.merge(%{"steps" => steps}, summary)
    }
  end

  defp render_modal(exchange, executions) do
    changes = ExchangeChanges.build(exchange, executions, :unmasked)

    render_component(&PipelineExecutionComponents.pipeline_executions_modal_body/1,
      executions: executions,
      changes: changes
    )
    |> LazyHTML.from_fragment()
  end

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()
  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  test "a request header a pipeline added shows as added; the response has no changes" do
    exchange =
      exchange(%{
        request_headers: %{"accept" => "*/*", "user-agent" => "curl/8", "x-env" => "staging"},
        original_request: %{
          "method" => "GET",
          "url" => "http://httpbin.org/anything",
          "headers" => %{"accept" => "*/*", "user-agent" => "curl/8"}
        }
      })

    steps = [
      %{
        "plugin" => "rewrite",
        "outcome" => "applied",
        "summary" => %{
          "transformations" => [%{"type" => "headers", "add" => %{"X-Env" => "staging"}}]
        }
      }
    ]

    doc = render_modal(exchange, [execution("e1", steps)])

    assert count(doc, "#pipeline-changes[data-state='ok']") == 1
    assert count(doc, "#pipeline-changes-scope") == 0
    assert count(doc, "#pipeline-changes-request[data-changed='true']") == 1

    assert count(
             doc,
             "#pipeline-changes-request-headers [data-header='x-env'][data-status='added']"
           ) == 1

    # Only what changed is listed; the rest is counted.
    assert count(doc, "#pipeline-changes-request-headers [data-status='same']") == 0
    assert text(doc, "#pipeline-changes-request-headers") =~ "2 other headers unchanged"
    assert count(doc, "#pipeline-changes-request-url") == 0

    assert count(doc, "#pipeline-changes-response[data-changed='false']") == 1
    assert text(doc, "#pipeline-changes-response-none") =~ "No changes"

    # The steps keep their own section beside the changes.
    assert count(doc, "#steps-e1-list-1[data-step-outcome='applied']") == 1
  end

  test "a card shows the revision that ran, compiled or interpreted" do
    interpreted = "e1" |> execution([]) |> Map.put(:pipeline_revision, 12)

    compiled =
      "e2"
      |> execution([], %{"compiled_pipelines_version" => 7})
      |> Map.put(:pipeline_revision, 3)

    doc = render_modal(exchange(%{}), [interpreted, compiled])

    assert text(doc, "#pipeline-execution-card-e1 [data-revision-badge]") =~ "rev 12"
    assert text(doc, "#pipeline-execution-card-e2 [data-revision-badge]") =~ "rev 3"
  end

  test "a card recorded before revisions shows none" do
    doc = render_modal(exchange(%{}), [execution("e1", [])])

    assert count(doc, "#pipeline-execution-card-e1 [data-revision-badge]") == 0
  end

  test "the shared facts once on top; the cards on the left, the changes on the right" do
    steps = [%{"plugin" => "rewrite", "outcome" => "applied", "summary" => %{}}]
    doc = render_modal(exchange(%{}), [execution("e1", steps)])

    assert count(doc, "#pipeline-executions-header #pipeline-executions-exchange-id") == 1
    assert count(doc, "#pipeline-executions-cascade #pipeline-execution-card-e1") == 1
    assert count(doc, "#pipeline-executions-cascade #steps-e1") == 1
    assert count(doc, "#pipeline-executions-cascade #pipeline-changes") == 0
    assert count(doc, "#pipeline-changes") == 1
  end

  describe "a cascade of pipelines" do
    defp step(id, plugin, path, outcome \\ "applied"),
      do: %{
        "id" => id,
        "plugin" => plugin,
        "outcome" => outcome,
        "path" => path,
        "summary" => %{}
      }

    defp cascade_execution(id, pipeline_id, order, steps, summary \\ %{}) do
      execution(
        id,
        steps,
        Map.merge(
          %{
            "pipeline_order" => order,
            "answered_by" => %{"pipeline_id" => "p3", "step_id" => "respond"}
          },
          summary
        )
      )
      |> Map.put(:pipeline_id, pipeline_id)
    end

    defp cascade(outer_steps \\ nil) do
      [
        cascade_execution(
          "e1",
          "p1",
          0,
          outer_steps ||
            [
              step("stamp", "rewrite", "before/0"),
              step("continue", "continue", "implementation/0"),
              step("response-headers", "rewrite", "after/0")
            ]
        ),
        cascade_execution("e2", "p2", 1, [
          step("check", "request", "before/0"),
          step("continue", "continue", "implementation/0")
        ]),
        cascade_execution("e3", "p3", 2, [
          step("health", "script", "implementation/0"),
          step("respond", "respond", "implementation/1", "responded")
        ])
      ]
    end

    test "each pipeline sits inside the one before it, between its Before and its After" do
      doc = render_modal(exchange(%{}), cascade())

      outer = "#pipeline-execution-card-e1"
      assert count(doc, "#{outer} > [data-inner-pipelines] > #pipeline-execution-card-e2") == 1

      assert count(
               doc,
               "#pipeline-execution-card-e2 > [data-inner-pipelines] > #pipeline-execution-card-e3"
             ) == 1

      # The outer pipeline's After comes after the inner pipelines, as it ran.
      assert count(doc, "#{outer} > #{outer}-request ~ [data-inner-pipelines]") == 1
      assert count(doc, "#{outer} > [data-inner-pipelines] ~ #{outer}-response") == 1
      assert count(doc, "#{outer}-request > #steps-e1-before") == 1
      assert count(doc, "#{outer}-request > #steps-e1-implementation") == 1
      assert count(doc, "#{outer}-response > #steps-e1-after") == 1
      assert count(doc, "#steps-e1-after-list-1[data-step-outcome='applied']") == 1
    end

    test "the innermost card is unfolded, the outer ones folded" do
      doc = render_modal(exchange(%{}), cascade())

      assert count(doc, "#pipeline-execution-card-e3[data-innermost='true']") == 1
      assert count(doc, "#steps-e3-implementation[open]") == 1
      assert count(doc, "#steps-e1-before[open]") == 0
      assert count(doc, "#steps-e1-after[open]") == 0
      assert count(doc, "#steps-e2-before[open]") == 0
      # A folded section still names its steps.
      assert text(doc, "#steps-e1-before > summary") =~ "stamp"
    end

    test "a section with a failed step stays unfolded on an outer card" do
      doc =
        render_modal(
          exchange(%{}),
          cascade([
            step("stamp", "rewrite", "before/0", "failed"),
            step("continue", "continue", "implementation/0")
          ])
        )

      assert count(doc, "#steps-e1-before[open]") == 1
      assert count(doc, "#steps-e1-implementation[open]") == 0
    end

    test "the pipeline that answered is marked, and the header names it once" do
      doc = render_modal(exchange(%{}), cascade())

      assert count(doc, "#pipeline-execution-card-e3[data-answered='true']") == 1
      assert count(doc, "#pipeline-execution-card-e1[data-answered='false']") == 1
      assert count(doc, "[data-stop='answered']") == 1

      assert text(doc, "#pipeline-executions-stop [data-stop='answered']") =~
               "Answered by step respond of Pipeline p3"
    end

    test "a record from before the sections draws on_receive above and on_send below" do
      doc =
        render_modal(
          exchange(%{}),
          cascade([
            step("stamp", "rewrite", "on_receive/0"),
            step("response-headers", "rewrite", "on_send/0")
          ])
        )

      assert count(doc, "#pipeline-execution-card-e1-request > #steps-e1-before") == 1
      assert count(doc, "#pipeline-execution-card-e1-response > #steps-e1-after") == 1
    end

    test "a card collapses its own steps and details, never its inner pipelines" do
      doc = render_modal(exchange(%{}), cascade())

      toggle = "#pipeline-execution-card-e1-toggle"
      assert count(doc, "#{toggle}[aria-expanded='true']") == 1

      click =
        doc |> LazyHTML.query(toggle) |> LazyHTML.attribute("phx-click") |> List.first()

      assert click =~ "#pipeline-execution-card-e1-request"
      assert click =~ "#pipeline-execution-card-e1-response"
      refute click =~ "e2"
      # What it hides holds the card's own steps and details only.
      assert count(doc, "#pipeline-execution-card-e1-request #pipeline-execution-card-e2") == 0
      assert count(doc, "#pipeline-execution-card-e1-response #pipeline-execution-card-e2") == 0

      assert count(
               doc,
               "#pipeline-execution-card-e1-response > #pipeline-execution-card-e1-details"
             ) == 1
    end

    test "Edit Pipeline opens the innermost pipeline that still exists" do
      [e1, e2, e3] = cascade()
      pipeline = fn id -> %{id: id, tenant_id: "t", name: id, priority: 1, description: nil} end

      executions = [
        %{e1 | pipeline: pipeline.("p1")},
        %{e2 | pipeline: pipeline.("p2")},
        e3
      ]

      assert PipelineExecutionComponents.edit_target_execution(executions).id == "e2"
      assert PipelineExecutionComponents.edit_target_execution([e3]) == nil
    end
  end

  test "a response body a pipeline rewrote shows as a line diff, and its step reads applied" do
    exchange =
      exchange(%{
        rewritten_bodies: %{
          "response" => %{
            "storage_type" => "inline_text",
            "text" => ~s({"ok": false, "n": 1}),
            "content_type" => "application/json",
            "size" => 21
          }
        }
      })

    # A Transform step on the response: no request phase (`skipped`), no
    # response head phase; its body outcome is the pipeline's
    # `summary.body.response`.
    steps = [%{"plugin" => "transform", "outcome" => "skipped", "summary" => %{}}]

    doc =
      render_modal(exchange, [
        execution("e1", steps, %{"body" => %{"response" => %{"status" => "applied"}}})
      ])

    assert count(doc, "#pipeline-changes-response[data-changed='true']") == 1
    assert count(doc, "#pipeline-changes-response-body[data-changed='true']") == 1
    assert text(doc, "#pipeline-changes-response-body-diff") =~ ~r/^-\s+"ok": true,$/m
    assert text(doc, "#pipeline-changes-response-body-diff") =~ ~r/^\+\s+"ok": false,$/m
    assert count(doc, "#pipeline-changes-response-body-full.hidden") == 1
    assert text(doc, "#pipeline-changes-request-none") =~ "No changes"

    # The badge covers the body phase: applied, not skipped.
    assert count(doc, "#steps-e1-list-1[data-step-outcome='applied']") == 1
    assert count(doc, "#steps-e1-list-1-response-body[data-body-outcome='applied']") == 1
  end

  test "a body the pipelines rewrote but whose before was recorded only in part is not diffed" do
    exchange =
      exchange(%{
        response_is_truncated: true,
        rewritten_bodies: %{
          "response" => %{"storage_type" => "inline_text", "text" => "after", "size" => 5}
        }
      })

    doc = render_modal(exchange, [execution("e1", [])])

    assert text(doc, "#pipeline-changes-response-body-no-diff") =~ "recorded only in part"
    assert count(doc, "#pipeline-changes-response-body-diff") == 0
  end

  test "a rewrite whose result was not kept says so" do
    doc =
      render_modal(exchange(), [
        execution("e1", [], %{"body" => %{"response" => %{"status" => "applied"}}})
      ])

    assert text(doc, "#pipeline-changes-response-body-not-shown") =~ "was not kept"
  end

  describe "a step that ran in the body phase without rewriting the body" do
    setup do
      %{step: %{"plugin" => "request", "response_body" => %{"outcome" => "applied"}}}
    end

    test "is no rewrite when the pipeline says the body is unchanged", %{step: step} do
      doc =
        render_modal(exchange(), [
          execution("e1", [step], %{"body" => %{"response" => %{"status" => "unchanged"}}})
        ])

      assert count(doc, "#pipeline-changes-response-body-not-shown") == 0
    end

    test "still reads as one on a recording with no pipeline outcome", %{step: step} do
      doc = render_modal(exchange(), [execution("e1", [step])])

      assert text(doc, "#pipeline-changes-response-body-not-shown") =~ "was not kept"
    end
  end

  test "an exchange without an original head still shows the URL the executions recorded" do
    steps = [%{"plugin" => "rewrite", "outcome" => "applied", "summary" => %{}}]

    executions = [
      %{
        execution("e1", steps, %{"pipeline_order" => 0})
        | transformed_url: "http://localhost:8080/anything"
      },
      %{
        execution("e2", [], %{"pipeline_order" => 1})
        | transformed_url: "http://localhost:8080/anything"
      }
    ]

    doc = render_modal(exchange(), executions)

    assert text(doc, "#pipeline-changes-scope") =~ "all 2 pipelines"
    assert count(doc, "#pipeline-changes-request-url[data-changed='true']") == 1
    assert count(doc, "#pipeline-changes-request-url-host[data-changed='true']") == 1
    assert count(doc, "#pipeline-changes-request-headers-not-kept") == 1
  end

  test "response headers the steps set or removed are listed with the returned value" do
    exchange =
      exchange(%{response_headers: %{"content-type" => "application/json", "x-cache" => "HIT"}})

    steps = [
      %{
        "plugin" => "rewrite",
        "outcome" => "skipped",
        "summary" => %{},
        "response" => %{
          "outcome" => "applied",
          "summary" => %{},
          "written" => [
            %{
              "at" => %{"in" => "response_headers", "name" => "X-Cache"},
              "op" => "set",
              "old" => nil,
              "new" => "HIT"
            },
            %{
              "at" => %{"in" => "response_headers", "name" => "server"},
              "op" => "remove",
              "old" => "nginx",
              "new" => nil
            }
          ]
        }
      }
    ]

    doc = render_modal(exchange, [execution("e1", steps)])

    assert count(
             doc,
             "#pipeline-changes-response-headers [data-header='x-cache'][data-status='set']"
           ) == 1

    assert count(
             doc,
             "#pipeline-changes-response-headers [data-header='server'][data-status='removed']"
           ) == 1

    assert count(doc, "#steps-e1-list-1[data-step-outcome='applied']") == 1
  end

  test "with the upstream's headers kept, response headers diff before against after" do
    exchange =
      exchange(%{
        response_headers: %{"content-type" => "application/json", "x-cache" => "HIT"},
        original_response: %{
          "headers" => %{
            "content-type" => "application/json",
            "x-cache" => "MISS",
            "server" => "gunicorn"
          }
        }
      })

    doc = render_modal(exchange, [execution("e1", [])])

    assert count(
             doc,
             "#pipeline-changes-response-headers [data-header='x-cache'][data-status='changed']"
           ) == 1

    assert count(
             doc,
             "#pipeline-changes-response-headers [data-header='server'][data-status='removed']"
           ) == 1

    assert count(doc, "#pipeline-changes-response-headers-not-kept") == 0
  end

  test "a step's badge is failed when any phase failed, whichever shape records the body" do
    steps = [
      %{"plugin" => "transform", "outcome" => "skipped", "summary" => %{}},
      %{
        "plugin" => "transform",
        "outcome" => "skipped",
        "summary" => %{},
        "response_body" => %{"outcome" => "failed", "error" => "boom"}
      },
      %{"plugin" => "rewrite", "outcome" => "skipped", "summary" => %{}}
    ]

    doc =
      render_component(&PipelineExecutionComponents.step_outcomes/1, id: "steps", steps: steps)
      |> LazyHTML.from_fragment()

    assert count(doc, "#steps-1[data-step-outcome='skipped']") == 1
    assert count(doc, "#steps-2[data-step-outcome='failed']") == 1
    assert text(doc, "#steps-2-response-body") =~ "boom"
    assert count(doc, "#steps-3[data-step-outcome='skipped']") == 1
  end

  test "a gone exchange says so instead of showing changes" do
    executions = [execution("e1", [])]

    doc =
      render_component(&PipelineExecutionComponents.pipeline_executions_modal_body/1,
        executions: executions,
        changes: %{state: :gone, pipeline_count: 1}
      )
      |> LazyHTML.from_fragment()

    assert count(doc, "#pipeline-changes-gone") == 1
    assert count(doc, "#pipeline-changes-request") == 0
  end

  describe "the forwarded URL of a request the recording keeps under the client's address" do
    # The codecs record the exchange's `url` and `Host` as the client sent
    # them (mock matching and recording use the client's address), so a
    # `rewrite_host` leaves both unchanged on the row; only the execution's
    # `transformed_url` says where the request went.
    @client_url "https://api.local:443/orders-api/v1/ping"
    @forwarded_url "https://localhost:8113/orders-api/v1/ping"

    defp rewritten_host_exchange(attrs \\ %{}) do
      headers = %{"host" => "api.local", "accept" => "application/json"}

      exchange(
        Map.merge(
          %{
            url: @client_url,
            request_headers: headers,
            original_request: %{"method" => "GET", "url" => @client_url, "headers" => headers}
          },
          attrs
        )
      )
    end

    defp rewrite_host_execution(extra_transformations \\ []) do
      steps = [
        %{
          "plugin" => "rewrite",
          "outcome" => "applied",
          "summary" => %{
            "rewrites" =>
              [%{"type" => "rewrite_host", "target_host" => "localhost:8113"}] ++
                extra_transformations
          }
        }
      ]

      %{
        execution("e1", steps)
        | original_url: "https://api.local/orders-api/v1/ping",
          transformed_url: @forwarded_url
      }
    end

    test "a rewrite_host shows the URL and the Host it was sent to" do
      doc = render_modal(rewritten_host_exchange(), [rewrite_host_execution()])

      assert count(doc, "#pipeline-changes-request[data-changed='true']") == 1
      assert count(doc, "#pipeline-changes-request-url[data-changed='true']") == 1
      assert text(doc, "#pipeline-changes-request-url") =~ "api.local:443"
      assert text(doc, "#pipeline-changes-request-url") =~ "localhost:8113"
      assert text(doc, "#pipeline-changes-request-url-host") =~ "localhost:8113"

      assert count(
               doc,
               "#pipeline-changes-request-headers [data-header='host'][data-status='changed']"
             ) == 1

      assert text(doc, "#pipeline-changes-request-headers [data-header='host']") =~
               "localhost:8113"

      assert count(doc, "#pipeline-changes-request-head-not-kept") == 0
      assert count(doc, "#pipeline-changes-request-none") == 0
      assert count(doc, "#pipeline-changes-request-url-unknown") == 0
    end

    test "a header a pipeline added still shows beside the moved host" do
      headers = %{"host" => "api.local", "accept" => "application/json", "x-env" => "dev"}
      exchange = rewritten_host_exchange(%{request_headers: headers})

      doc =
        render_modal(exchange, [
          rewrite_host_execution([%{"type" => "headers", "add" => %{"X-Env" => "dev"}}])
        ])

      assert count(
               doc,
               "#pipeline-changes-request-headers [data-header='x-env'][data-status='added']"
             ) == 1

      assert count(
               doc,
               "#pipeline-changes-request-headers [data-header='host'][data-status='changed']"
             ) == 1

      assert count(doc, "#pipeline-changes-request-url[data-changed='true']") == 1
    end

    test "an execution that did not move the URL shows no URL change, whatever the port form" do
      headers = %{"host" => "api.local", "accept" => "application/json", "x-env" => "dev"}
      exchange = rewritten_host_exchange(%{request_headers: headers})

      execution = %{
        rewrite_host_execution()
        | transformed_url: "https://api.local/orders-api/v1/ping"
      }

      doc = render_modal(exchange, [execution])

      assert count(doc, "#pipeline-changes-request-url") == 0
      assert count(doc, "#pipeline-changes-request-headers [data-header='host']") == 0
      assert count(doc, "#pipeline-changes-request-headers [data-header='x-env']") == 1
    end

    test "the last pipeline in cascade order gives the forwarded URL" do
      first = %{
        rewrite_host_execution()
        | id: "e1",
          summary: %{"steps" => [], "pipeline_order" => 0},
          transformed_url: "https://other.local:9000/orders-api/v1/ping"
      }

      last = %{
        rewrite_host_execution()
        | id: "e2",
          summary: %{"steps" => [], "pipeline_order" => 1}
      }

      # Passed out of order: the cascade order decides.
      doc = render_modal(rewritten_host_exchange(), [last, first])

      assert text(doc, "#pipeline-changes-request-url-host") =~ "localhost:8113"
      refute text(doc, "#pipeline-changes-request-url") =~ "other.local"
    end

    test "an HTTP/2 exchange, recorded under the client's :authority too, shows the same" do
      headers = %{"host" => "api.local", "user-agent" => "mint/1.10.1"}

      exchange =
        rewritten_host_exchange(%{
          url: "https://api.local/orders-api/v1/ping",
          client_protocol: "HTTP/2",
          upstream_protocol: "HTTP/2",
          request_headers: headers,
          original_request: %{
            "method" => "GET",
            "url" => "https://api.local/orders-api/v1/ping",
            "headers" => headers
          }
        })

      doc = render_modal(exchange, [rewrite_host_execution()])

      assert text(doc, "#pipeline-changes-request-url-host") =~ "localhost:8113"

      assert count(
               doc,
               "#pipeline-changes-request-headers [data-header='host'][data-status='changed']"
             ) == 1
    end

    test "without executions or a connection the forwarded URL is reported as not recorded" do
      # The expanded row draws the view without executions; the modal never does.
      doc =
        render_component(&ExchangeChanges.changes/1,
          changes: ExchangeChanges.build(rewritten_host_exchange(), [], :unmasked)
        )
        |> LazyHTML.from_fragment()

      assert count(doc, "#pipeline-changes-request-url-unknown") == 1
      assert count(doc, "#pipeline-changes-request-url") == 0
      assert count(doc, "#pipeline-changes-request-none") == 0
      assert count(doc, "#pipeline-changes-request-head-not-kept") == 0
    end

    test "with the original head kept, a head with no change says No changes, not that it was not kept" do
      doc =
        render_modal(rewritten_host_exchange(), [
          %{
            rewrite_host_execution()
            | transformed_url: "https://api.local/orders-api/v1/ping"
          }
        ])

      assert count(doc, "#pipeline-changes-request-head-not-kept") == 0
      assert count(doc, "#pipeline-changes-request-none") == 1
    end
  end

  test "the header sums every execution's reductions; each card shows its own" do
    exchange = exchange(%{})

    executions = [
      Map.put(execution("e1", []), :reductions, 12_000),
      Map.put(execution("e2", []), :reductions, 345),
      # A row written before steps counted them adds nothing.
      execution("e3", [])
    ]

    doc = render_modal(exchange, executions)

    assert text(doc, "#pipeline-executions-header-reductions") =~ "12,345"
    assert String.trim(text(doc, "#pipeline-execution-card-e1-reductions")) == "12.0k red"
    assert String.trim(text(doc, "#pipeline-execution-card-e2-reductions")) == "345 red"
    assert count(doc, "#pipeline-execution-card-e3-reductions") == 0
  end

  test "no reductions line for executions written before they were counted" do
    doc = render_modal(exchange(%{}), [execution("e1", [])])
    assert count(doc, "#pipeline-executions-header-reductions") == 0
  end
end
