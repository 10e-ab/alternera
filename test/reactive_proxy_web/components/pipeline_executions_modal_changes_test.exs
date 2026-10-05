defmodule ReactiveProxyWeb.Components.PipelineExecutionsModalChangesTest do
  @moduledoc """
  The Pipeline Executions modal (`pipeline_executions_modal_body/1`): its
  Changes view (`ExchangeChanges`) built from what an exchange recorded —
  a request header a pipeline added, a response body a pipeline rewrote,
  the net effect of several pipelines, data that was not kept — and each
  step's badge covering every phase the step ran in.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias ReactiveProxyWeb.Components.ExchangeChanges
  alias ReactiveProxyWeb.Components.PipelineExecutionComponents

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
        "plugin" => "request_transform",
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

    # A body-only Response Transform: no request phase (`skipped`), no
    # response head phase; its body outcome is the pipeline's
    # `summary.body.response`.
    steps = [%{"plugin" => "response_transform", "outcome" => "skipped", "summary" => %{}}]

    doc =
      render_modal(exchange, [
        execution("e1", steps, %{"body" => %{"response" => %{"status" => "applied"}}})
      ])

    assert count(doc, "#pipeline-changes-response[data-changed='true']") == 1
    assert count(doc, "#pipeline-changes-response-body[data-changed='true']") == 1
    assert text(doc, "#pipeline-changes-response-body-diff") =~ ~r/^-\s+"ok": true$/m
    assert text(doc, "#pipeline-changes-response-body-diff") =~ ~r/^\+\s+"ok": false$/m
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

  test "an exchange without an original head still shows the URL the executions recorded" do
    steps = [%{"plugin" => "request_transform", "outcome" => "applied", "summary" => %{}}]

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
        "plugin" => "response_transform",
        "outcome" => "skipped",
        "summary" => %{},
        "response" => %{
          "outcome" => "applied",
          "summary" => %{
            "transformations" => [
              %{"type" => "headers", "set" => %{"X-Cache" => "HIT"}, "remove" => ["server"]}
            ]
          }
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
      %{"plugin" => "response_transform", "outcome" => "skipped", "summary" => %{}},
      %{
        "plugin" => "response_transform",
        "outcome" => "skipped",
        "summary" => %{},
        "response_body" => %{"outcome" => "failed", "error" => "boom"}
      },
      %{"plugin" => "request_transform", "outcome" => "skipped", "summary" => %{}}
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
end
