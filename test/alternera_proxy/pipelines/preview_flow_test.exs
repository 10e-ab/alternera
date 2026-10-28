defmodule AlterneraProxy.Pipelines.PreviewFlowTest do
  @moduledoc """
  The editor's preview under the flow (spec 056 S1, `contracts/the-flow.md`
  "Editor and preview"; research R11):

    * the response side (the steps below the pivot) runs on the response
      the pivot brought back, the recorded one;
    * a pivotless flow's response is the flow's own: the preview shows it
      as the answer, and the upstream node says it was not called;
    * the divider's state: `continue`, `upstream`, `none` (no pivot, makes
      the response), `empty` (no pivot, cannot produce one);
    * a saved Request call replays into the step's current targets (FR-073).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  defp exchange do
    %{
      id: "019a0000-0000-7000-8000-000000000001",
      tenant_id: @tenant,
      method: "GET",
      url: "https://api.example.com/orders",
      request_headers: %{"accept" => "application/json"},
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true})
    }
  end

  defp pipeline(flow, extra \\ %{}) do
    Map.merge(
      %{
        id: "p",
        name: "orders",
        tenant_id: @tenant,
        host_pattern: "api.example.com",
        conditions: [],
        flow: flow,
        on_error: []
      },
      extra
    )
  end

  defp set_response_header(id, name),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => "1"}}]}
    }

  defp set_request_header(id, name),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => "1"}}]}
    }

  defp produce(id, body),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => ~s|return "#{body}"|}
    }

  defp run(pipeline),
    do: Preview.run(pipeline, exchange(), body_transformations_enabled: true, body_cap: 10_000)

  test "the steps below the pivot run on the recorded response" do
    result =
      run(
        pipeline([
          set_request_header("up", "x-up"),
          %{"id" => "next", "plugin" => "continue"},
          set_response_header("down", "x-down")
        ])
      )

    assert result.request.after.headers["x-up"] == "1"
    assert result.response.after.headers["x-down"] == "1"
    assert result.pivot == %{state: "continue", step_id: "next"}
  end

  test "an Upstream pivot" do
    result =
      run(
        pipeline([%{"id" => "up", "plugin" => "upstream"}, set_response_header("down", "x-down")])
      )

    assert result.pivot == %{state: "upstream", step_id: "up"}
    assert result.response.after.headers["x-down"] == "1"
  end

  test "a pivotless flow's own response is the answer; the upstream is not called" do
    result = run(pipeline([produce("make", "made here")]))

    assert result.pivot == %{state: "none", step_id: nil}
    assert %{status: :respond, answer: %{body: "made here"}} = result.request_stop
    assert result.upstream.state == "not_called"
  end

  test "a pivotless flow that cannot produce a response" do
    result = run(pipeline([set_request_header("up", "x-up")]))
    assert result.pivot == %{state: "empty", step_id: nil}
    assert %{status: :error, error: %{type: "no_response"}} = result.request_stop
  end

  test "a saved call replays into the step's current targets" do
    step = %{
      "id" => "google",
      "plugin" => "request",
      "settings" => %{
        "method" => "GET",
        "url" => "https://backend.example/languages",
        "proxy_user_id" => "0192f0c4-0000-7000-8000-000000000001",
        "targets" => [%{"output" => "status", "to" => %{"in" => "vars", "name" => "now_here"}}]
      }
    }

    saved = %{
      "google" => %{
        "plugin" => "request",
        "fingerprint" => nil,
        "ran_at" => "2026-10-16T12:00:00.000000Z",
        "source" => "run",
        "summary" => %{status: 200},
        # Saved when the step still wrote to another variable.
        "writes" => [[%{"in" => "vars", "name" => "used_to_be"}, 200]],
        "writes_kept" => true,
        # The response the call got, which the replay reads.
        "record" => %{
          "request" => %{"method" => "GET", "url" => "https://backend.example/languages"},
          "response" => %{
            "status" => 200,
            "headers" => [["content-type", "application/json"]],
            "body" => %{"text" => ~s({"x":1}), "size" => 7, "truncated" => false}
          }
        }
      }
    }

    result =
      run(pipeline([step, %{"id" => "next", "plugin" => "continue"}], %{step_outputs: saved}))

    outcome = Enum.find(result.request_outcomes, &(&1[:id] == "google"))
    assert outcome[:vars]["now_here"] == 200
    refute Map.has_key?(outcome[:vars] || %{}, "used_to_be")
  end
end
