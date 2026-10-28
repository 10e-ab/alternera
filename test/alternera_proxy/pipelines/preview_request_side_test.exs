defmodule AlterneraProxy.Pipelines.PreviewRequestSideTest do
  @moduledoc """
  The preview's request side as the cascade runs it: the pipeline's path
  template values are on the request before its steps run
  (`Runner.put_path_params/2`), and a request head phase that answered or
  failed ends the request side, so no request body step runs after it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  defp exchange(attrs) do
    Map.merge(
      %{
        id: "019a0000-0000-7000-8000-000000000001",
        tenant_id: @tenant,
        method: "POST",
        url: "https://api.example.com/orders/42",
        request_headers: %{"content-type" => "text/plain"},
        request_text_body: "body",
        request_body_size: 4,
        status_code: 200,
        response_headers: %{"content-type" => "text/plain"},
        response_text_body: "ok"
      },
      attrs
    )
  end

  defp pipeline(sections) do
    Map.merge(
      %{
        id: "p",
        name: "orders",
        tenant_id: @tenant,
        host_pattern: "api.example.com",
        conditions: [%{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}],
        before: [],
        implementation: [%{"id" => "continue", "plugin" => "continue"}],
        after: [],
        on_error: []
      },
      sections
    )
  end

  defp run(pipeline, exchange),
    do: Preview.run(pipeline, exchange, body_transformations_enabled: true, body_cap: 1_000)

  test "the steps read the path template's values, as on traffic" do
    respond = %{
      "id" => "answer",
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => "order ${path.id}"}
    }

    result = run(pipeline(%{before: [respond]}), exchange(%{}))

    assert %{status: :respond, answer: %{body: "order 42"}} = result.request_stop
  end

  test "no request body step runs after the request head phase failed" do
    fail = %{
      "id" => "bad",
      "plugin" => "fail",
      "settings" => %{"type" => "teapot", "message" => "no", "status" => 418}
    }

    append = %{
      "id" => "append",
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

    result = run(pipeline(%{before: [fail, append]}), exchange(%{}))

    assert result.request_stop.status == :error
    assert result.bodies.request == nil
    refute Enum.any?(result.request_outcomes, &(&1.id == "append" and &1.outcome == :applied))
    # The Fail step's status reaches the client (spec 065, D1).
    assert result.response.before.status == 418
  end
end
