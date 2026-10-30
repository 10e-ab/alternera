defmodule AlterneraProxy.Pipelines.ApiActionsPreviewOuterTest do
  @moduledoc """
  `ApiActions.preview/2` (the MCP tool `preview_pipeline`, the API's
  preview) of a pipeline nested in a cascade runs with the pipelines
  placed before it on the exchange (`PreviewInputs`' `outer`), as the
  editor's preview does: their response side runs on the way out, and
  their On error takes what this pipeline's own leaves unanswered; and
  it starts from the variables and context they recorded on the exchange,
  with what the caller passes over them.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.ApiActions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxy.TestHelpers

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

    execution(tenant, exchange, outer, 0, [
      %{
        "path" => "before/0",
        "outcome" => "applied",
        "vars" => %{"request_id" => "r-1"},
        "context" => %{"label" => "acme"}
      }
    ])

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

  defp execution(tenant, exchange, pipeline, order, steps \\ []) do
    PipelineFactory.insert_pipeline_execution(%{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      summary: %{"format" => 2, "pipeline_order" => order, "steps" => steps}
    })
  end

  # Continue, then an After step that puts `value` on the response as
  # `x-seen`.
  defp seeing(value) do
    %{
      implementation: [@continue],
      after: [
        %{
          "id" => "seen",
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-seen" => value}}]}
        }
      ]
    }
  end

  defp seen(result), do: get_in(result, ["response", "after", "headers", "x-seen"])

  defp preview(ctx, arguments \\ %{}) do
    assert {:ok, result} =
             arguments
             |> Map.merge(%{pipeline_id: ctx.own.id, exchange_id: ctx.exchange.id})
             |> ApiActions.preview(ctx.context)

    result |> Jason.encode!() |> Jason.decode!()
  end

  test "a connected exchange previews the same once the traffic is deleted", ctx do
    assert {:ok, connected} =
             ctx.own
             |> Ash.Changeset.for_update(
               :connect_exchange,
               %{source_exchange_id: ctx.exchange.id},
               authorize?: false
             )
             |> Ash.update()

    id = Ecto.UUID.dump!(ctx.exchange.id)
    tenant_id = Ecto.UUID.dump!(ctx.context.tenant)

    Repo.query!("DELETE FROM pipeline_executions WHERE tenant_id = $1 AND exchange_id = $2", [
      tenant_id,
      id
    ])

    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", [tenant_id, id])

    assert {:ok, result} = ApiActions.preview(%{pipeline_id: connected.id}, ctx.context)
    result = result |> Jason.encode!() |> Jason.decode!()

    assert get_in(result, ["way_out", "response", "after", "headers", "x-outer"]) == "way-out"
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

  test "an outer pipeline's recorded variable does not reach the pipeline inside (spec 063 S3)",
       ctx do
    # Its variables are its own: context is how it hands a value inward.
    assert ctx |> preview(seeing("[${var.request_id}]")) |> seen() == "[]"
  end

  test "on the way out an outer pipeline's After reads the variables its request side recorded",
       ctx do
    # As on traffic (spec 063 S3): each pipeline runs with its own. The
    # preview does not run the outer request side, so the value is the
    # recorded one ("r-1"), not what its Before would write now.
    ctx.outer
    |> Ash.Changeset.for_update(:update, %{
      before: [
        %{
          "id" => "id",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "mode" => "full_body",
            "source" => ~s(return "now"),
            "target" => %{"in" => "vars", "name" => "request_id"}
          }
        }
      ],
      after: [
        %{
          "id" => "mark",
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "headers", "set" => %{"x-outer" => "[${var.request_id}]"}}]
          }
        }
      ]
    })
    |> Ash.update!(authorize?: false, tenant: ctx.context.tenant)

    result = preview(ctx)

    assert get_in(result, ["way_out", "response", "after", "headers", "x-outer"]) == "[r-1]"
  end

  test "the variables shown are this pipeline's own after the way out", ctx do
    own_write = %{
      "id" => "own-var",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "mode" => "full_body",
        "source" => ~s(return "mine"),
        "target" => %{"in" => "vars", "name" => "who"}
      }
    }

    result = preview(ctx, %{before: [own_write], implementation: [@answer]})

    assert result["way_out"]
    assert result["variables"]["vars"] == %{"who" => "mine"}
  end

  test "a step reads the context an outer pipeline recorded", ctx do
    assert ctx |> preview(seeing("[${context.label}]")) |> seen() == "[acme]"
  end

  test "a context value the caller passes replaces the recorded one", ctx do
    arguments = Map.put(seeing("[${context.label}]"), :context_values, %{"label" => "given"})

    assert ctx |> preview(arguments) |> seen() == "[given]"
  end

  test "an unsaved pipeline starts from no recorded value", ctx do
    assert {:ok, result} =
             seeing("[${var.request_id}]")
             |> Map.merge(%{host_pattern: "outer.example.test", exchange_id: ctx.exchange.id})
             |> ApiActions.preview(ctx.context)

    assert result |> Jason.encode!() |> Jason.decode!() |> seen() == "[]"
  end
end
