defmodule ReactiveProxy.Pipelines.ApiActionsPreviewOuterTest do
  @moduledoc """
  `ApiActions.preview/2` (the MCP tool `preview_pipeline`, the API's
  preview) of a pipeline nested in a cascade runs with the pipelines
  placed before it on the exchange (`PreviewInputs`' `outer`), as the
  editor's preview does: their response side runs on the way out, and
  their On error takes what this pipeline's own leaves unanswered.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.PipelineFactory
  alias ReactiveProxy.Pipelines.ApiActions
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.TestHelpers

  @continue %{"id" => "continue", "plugin" => "continue", "settings" => %{}}

  @answer %{
    "id" => "answer",
    "plugin" => "respond",
    "settings" => %{"status" => 200, "body" => "own answer", "content_type" => "text/plain"}
  }

  @fail %{
    "id" => "bad",
    "plugin" => "fail",
    "settings" => %{"type" => "teapot", "message" => "no", "status" => 418}
  }

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :log_viewer)

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://outer.example.test/orders",
        status_code: 200,
        request_headers: %{},
        response_headers: %{"content-type" => "text/plain"},
        response_text_body: "upstream",
        response_content_type: "text/plain",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    outer =
      nested(tenant, 10, %{
        implementation: [@continue],
        after: [
          %{
            "id" => "mark",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"x-outer" => "way-out"}}]
            }
          }
        ],
        on_error: [
          %{
            "id" => "handle",
            "plugin" => "respond",
            "settings" => %{
              "status" => 503,
              "body" => "outer handled",
              "content_type" => "text/plain"
            }
          }
        ]
      })

    own = nested(tenant, 50, %{implementation: [@answer]})

    execution(tenant, exchange, outer, 0)
    execution(tenant, exchange, own, 1)

    {:ok, exchange: exchange, own: own, outer: outer, context: %{actor: actor, tenant: tenant.id}}
  end

  defp nested(tenant, priority, sections) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Nested #{priority} #{System.unique_integer([:positive])}",
          host_pattern: "outer.example.test",
          priority: priority,
          enabled: true,
          conditions: [],
          before: [],
          implementation: [],
          after: [],
          on_error: []
        },
        sections
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp execution(tenant, exchange, pipeline, order) do
    PipelineFactory.insert_pipeline_execution(%{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      summary: %{"format" => 2, "pipeline_order" => order, "steps" => []}
    })
  end

  defp preview(ctx, arguments \\ %{}) do
    assert {:ok, result} =
             arguments
             |> Map.merge(%{pipeline_id: ctx.own.id, exchange_id: ctx.exchange.id})
             |> ApiActions.preview(ctx.context)

    result |> Jason.encode!() |> Jason.decode!()
  end

  test "the outer pipelines' response side runs on the way out", ctx do
    result = preview(ctx)

    assert get_in(result, ["way_out", "response", "after", "headers", "x-outer"]) == "way-out"
  end

  test "an outer pipeline's On error answers what this one's leaves unanswered", ctx do
    result = preview(ctx, %{implementation: [@fail]})

    assert [%{"pipeline_id" => outer_id}] = result["outer_on_error"]
    assert outer_id == ctx.outer.id
    assert Jason.encode!(result) =~ "outer handled"
  end
end
