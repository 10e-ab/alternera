defmodule AlterneraProxy.Pipelines.PreviewContextTest do
  @moduledoc """
  Context in the preview (spec 063 FR-022): what the previewed pipeline
  writes, its own later steps read, on the request side and on its
  response side, as the cascade lets them (`Runner.cascade_step/2`); the
  pipelines outside it (`:outer`), entered before it, do not.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  @exchange %{
    id: "019a0000-0000-7000-8000-000000000001",
    tenant_id: @tenant,
    method: "GET",
    url: "https://api.example.com/orders",
    request_headers: %{"x-id" => "r1"},
    status_code: 200,
    response_headers: %{"content-type" => "text/plain"},
    response_text_body: "upstream"
  }

  defp script(id, source, target),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source, "target" => target}
    }

  # Copies what the step sees of context.request_id into `target`.
  defp read_into(id, target),
    do: script(id, ~s|return context.request_id or "none"|, target)

  defp header(name), do: %{"in" => "response_headers", "name" => name}

  defp pipeline(id, attrs) do
    Map.merge(
      %{
        id: id,
        name: id,
        tenant_id: @tenant,
        host_pattern: "api.example.com",
        conditions: [],
        before: [],
        implementation: [],
        after: [],
        on_error: []
      },
      attrs
    )
  end

  defp owner do
    pipeline("owner", %{
      context: [%{"name" => "request_id", "type" => "text"}],
      before: [
        script("write", ~s|return req.headers["x-id"]|, %{
          "in" => "context",
          "name" => "request_id"
        }),
        read_into("before-read", %{"in" => "vars", "name" => "own_before"})
      ],
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "answer"}
        }
      ],
      after: [read_into("after-read", header("x-own"))]
    })
  end

  defp request_read(result),
    do: Enum.find(result.request_outcomes, &(&1.id == "before-read")).vars["own_before"]

  test "the pipeline's later steps read the context its earlier step wrote" do
    result = Preview.run(owner(), @exchange)

    assert request_read(result) == "r1"
    assert result.response.after.headers["x-own"] == "r1"
  end

  test "an outer pipeline, entered before it, does not read it on the way out" do
    outer =
      pipeline("outer", %{
        implementation: [%{"id" => "continue", "plugin" => "continue"}],
        after: [read_into("outer-read", header("x-outer"))]
      })

    result = Preview.run(owner(), @exchange, outer: [outer])

    assert request_read(result) == "r1"
    assert result.response.after.headers["x-own"] == "r1"
    assert result.way_out.response.after.headers["x-outer"] == "none"
  end
end
