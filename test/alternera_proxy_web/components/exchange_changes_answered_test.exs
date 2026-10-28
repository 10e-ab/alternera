defmodule AlterneraProxyWeb.Components.ExchangeChangesAnsweredTest do
  @moduledoc """
  `ExchangeChanges` says who made a response that is not the upstream's as
  it came back: the proxy's error answer to a pipeline failure, a
  pipeline's own answer, or a response cache's hit. Such a response is a
  change even with no header or body row, never "No changes".
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.ExchangeChanges

  @url "http://e062s.test/z?boom=1"

  defp exchange(attrs) do
    Map.merge(
      %{
        id: "01a10000-0000-7000-8000-0000000000a1",
        tenant_id: nil,
        method: "GET",
        url: @url,
        request_headers: %{"host" => "e062s.test"},
        original_request: nil,
        forwarded_url: nil,
        forwarded_host: nil,
        request_storage_type: nil,
        request_body_size: 0,
        status_code: 429,
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: nil,
        response_body_size: 0,
        rewritten_bodies: nil,
        answered_by: nil,
        upstream: "not_called",
        termination: nil
      },
      attrs
    )
  end

  # An execution as read back from jsonb: the summary's keys are strings.
  defp execution(summary) do
    %{
      id: "e1",
      pipeline: %{id: "p1", name: "062 test · store"},
      pipeline_id: "p1",
      original_url: @url,
      transformed_url: @url,
      success: false,
      inserted_at: ~U[2026-10-23 08:47:46Z],
      summary: Map.merge(%{"steps" => [], "pipeline_order" => 0}, summary)
    }
  end

  @failure %{
    "error" => %{
      "type" => "quota_exceeded",
      "message" => "slow down",
      "status" => 429,
      "step_id" => "script-1",
      "step" => %{"id" => "script-1", "plugin" => "script", "pipeline_name" => "062 test · store"}
    }
  }

  defp response(exchange, executions),
    do: ExchangeChanges.build(exchange, executions, :unmasked).response

  defp answered_line(exchange, executions) do
    html =
      render_component(&ExchangeChanges.changes/1,
        changes: ExchangeChanges.build(exchange, executions, :unmasked)
      )

    doc = LazyHTML.from_fragment(html)

    line =
      case LazyHTML.query(doc, "#pipeline-changes-response-answered") |> Enum.to_list() do
        [node] -> LazyHTML.text(node)
        [] -> nil
      end

    none? = LazyHTML.query(doc, "#pipeline-changes-response-none") |> Enum.any?()
    {line, none?}
  end

  test "the proxy's error answer to a failure nothing answered" do
    exchange = exchange(%{})
    executions = [execution(@failure)]

    assert %{
             by: :error_answer,
             status: 429,
             type: "quota_exceeded",
             step_id: "script-1",
             pipeline: "062 test · store"
           } = response(exchange, executions).answered

    {line, none?} = answered_line(exchange, executions)
    refute none?

    assert line =~
             "Answered by the proxy with the pipeline error answer (429): " <>
               "step script-1 of 062 test · store failed with quota_exceeded"
  end

  test "a failure after the response head is a cut-off exchange, not an answer" do
    exchange = exchange(%{status_code: 200, upstream: "called", termination: :proxy_closed})

    assert response(exchange, [execution(@failure)]).answered == nil
  end

  test "a pipeline's own answer, without calling the upstream" do
    exchange = exchange(%{status_code: 200, answered_by: "pipeline"})

    executions = [
      execution(%{"answered_by" => %{"pipeline_id" => "p1", "step_id" => "respond-1"}})
    ]

    assert %{by: :pipeline, step_id: "respond-1", pipeline: "062 test · store"} =
             response(exchange, executions).answered

    {line, false} = answered_line(exchange, executions)

    assert line =~
             "Answered by step respond-1 of 062 test · store, without calling the upstream."
  end

  test "the framing headers the proxy writes are not listed as a pipeline's" do
    exchange =
      exchange(%{
        status_code: 200,
        answered_by: "pipeline",
        original_response: %{"headers" => %{"content-type" => "text/plain"}},
        response_headers: %{
          "content-type" => "text/plain",
          "Connection" => "keep-alive",
          "Content-Length" => "26",
          "x-ctx" => "ui-check"
        }
      })

    executions = [
      execution(%{"answered_by" => %{"pipeline_id" => "p1", "step_id" => "respond-1"}})
    ]

    rows = response(exchange, executions).header_rows
    names = Enum.map(rows, & &1.name)

    assert %{name: "x-ctx", status: :added} = Enum.find(rows, &(&1.name == "x-ctx"))
    refute "Connection" in names
    refute "Content-Length" in names
  end

  test "a mock in place of a pipeline's own answer (spec 067)" do
    exchange = exchange(%{status_code: 200, answered_by: "mock"})

    executions = [
      execution(%{
        "answered_by" => %{"test_id" => "t1"},
        "replaced_answer_of" => %{"pipeline_id" => "p1", "step_id" => "respond-1"}
      })
    ]

    assert %{by: :mock, step_id: "respond-1", pipeline: "062 test · store"} =
             response(exchange, executions).answered

    {line, none?} = answered_line(exchange, executions)
    refute none?

    assert line =~
             "Answered by a mock in place of step respond-1 of 062 test · store, " <>
               "without calling the upstream."
  end

  test "a pipeline deleted since is named by the name it last had" do
    exchange = exchange(%{status_code: 200, answered_by: "pipeline"})

    deleted =
      %{"answered_by" => %{"pipeline_id" => "p1", "step_id" => "respond-1"}}
      |> execution()
      |> Map.merge(%{pipeline: nil, deleted_pipeline_name: "old inner"})

    assert %{pipeline: "old inner"} = response(exchange, [deleted]).answered
  end

  test "a pipeline's answer in place of the upstream's response" do
    exchange = exchange(%{status_code: 503, answered_by: "pipeline", upstream: "replaced"})

    executions = [
      execution(%{"answered_by" => %{"pipeline_id" => "p1", "step_id" => "respond-1"}})
    ]

    {line, false} = answered_line(exchange, executions)
    assert line =~ "in place of the upstream's response."
  end

  test "a response cache's hit" do
    exchange = exchange(%{status_code: 200, answered_by: "cache"})

    {line, false} = answered_line(exchange, [execution(%{})])
    assert line =~ "Answered from the response cache: the upstream was not called."
  end

  test "the upstream's response as it came back has no line and no changes" do
    exchange = exchange(%{status_code: 200, upstream: "called"})

    assert response(exchange, [execution(%{})]).answered == nil
    assert {nil, true} = answered_line(exchange, [execution(%{})])
  end
end
