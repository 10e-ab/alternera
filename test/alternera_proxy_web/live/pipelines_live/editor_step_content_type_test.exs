defmodule AlterneraProxyWeb.PipelinesLive.EditorStepContentTypeTest do
  @moduledoc """
  A Transform or Respond step added in the editor starts with the content
  type its place on the preview exchange carries
  (`Pipelines.Preview.step_content_type/4`): a Transform's its side's
  header as the enabled body steps before it leave it, a Respond's the
  response's, which its answer replaces. A Transform's Content type field
  stores `content_type`, trimmed, and clearing it drops the setting.
  """

  # async: false — the step input runs the body phase only with body
  # transformations on, read from the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Content Type Tenant #{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://types.example.com/orders",
        status_code: 200,
        request_headers: %{"content-type" => "application/json"},
        response_headers: %{"content-type" => "application/xml"},
        request_text_body: ~s({"qty": 1}),
        request_content_type: "application/json",
        response_text_body: "<ok/>",
        response_content_type: "application/xml",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    admin = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, exchange: exchange}
  end

  defp pipeline(tenant, exchange, sections \\ %{}) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(
          Map.merge(
            %{
              tenant_id: tenant.id,
              name: "Content Type #{System.unique_integer([:positive])}",
              host_pattern: "types.example.com",
              priority: 50,
              source_exchange_id: exchange && exchange.id,
              on_receive: []
            },
            sections
          )
        ),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    # The settings cache entry is what the step input reads; write it last.
    update_tenant_and_sync(tenant, %{body_transformations_enabled: true})
    pipeline
  end

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  # `:request` appends the step to Before, `:response` to After.
  defp add_step(view, side, plugin) do
    list = section(side)

    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})

    view
  end

  defp section(:request), do: "before"
  defp section(:response), do: "after"

  defp content_type(view, side, index) do
    view
    |> element("#pipeline-step-#{section(side)}-#{index}-content-type")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("value")
    |> List.first()
  end

  @csv %{
    "plugin" => "transform",
    "settings" => %{
      "actions" => [%{"action" => "replace", "value" => "a,b"}],
      "content_type" => "text/csv"
    }
  }

  test "a new Transform starts with its side's content type", ctx do
    view = open(ctx.conn, pipeline(ctx.tenant, ctx.exchange))

    add_step(view, :request, "transform")
    assert content_type(view, :request, 0) == "application/json"

    add_step(view, :response, "transform")
    assert content_type(view, :response, 0) == "application/xml"
  end

  test "a new Respond starts with the response's content type, on either side", ctx do
    view = open(ctx.conn, pipeline(ctx.tenant, ctx.exchange))

    add_step(view, :request, "respond")
    assert content_type(view, :request, 0) == "application/xml"

    add_step(view, :response, "respond")
    assert content_type(view, :response, 0) == "application/xml"
  end

  test "an earlier step's content type is the one a new step sees", ctx do
    view = open(ctx.conn, pipeline(ctx.tenant, ctx.exchange, %{on_send: [@csv]}))

    # After holds the CSV step: the new step comes after it.
    add_step(view, :response, "transform")
    assert content_type(view, :response, 1) == "text/csv"

    # The other side is untouched by it.
    add_step(view, :request, "transform")
    assert content_type(view, :request, 0) == "application/json"
  end

  test "without an exchange the field starts empty", ctx do
    view = open(ctx.conn, pipeline(ctx.tenant, nil))

    add_step(view, :request, "transform")
    assert content_type(view, :request, 0) == ""
  end

  test "typing a content type stores it, trimmed; clearing it drops the setting", ctx do
    pipeline = pipeline(ctx.tenant, ctx.exchange)
    view = open(ctx.conn, pipeline)
    add_step(view, :request, "transform")

    name = "pipeline-step-before-0-content-type"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => " text/plain "})
    save(view, pipeline)

    assert [%{"settings" => %{"content_type" => "text/plain"}}] = stored(pipeline, ctx.tenant)

    # A save leaves the editor; the stored step opens with its content type.
    view = open(ctx.conn, pipeline)
    assert content_type(view, :request, 0) == "text/plain"

    view |> element("##{name}") |> render_change(%{"_target" => [name], name => ""})
    save(view, pipeline)

    assert [%{"settings" => settings}] = stored(pipeline, ctx.tenant)
    refute Map.has_key?(settings, "content_type")
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  # The stored steps of Before.
  defp stored(pipeline, tenant) do
    Pipeline
    |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
    |> Flow.split()
    |> Map.fetch!(:request)
  end
end
