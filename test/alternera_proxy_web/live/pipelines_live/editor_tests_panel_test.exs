defmodule AlterneraProxyWeb.PipelinesLive.EditorTestsPanelTest do
  @moduledoc """
  Spec 067 S3 (T033–T035): the pipeline editor preview's **Save as
  pipeline test**, in the flow's Parallel layout. The flow's own Tests tab
  (`FlowTestsPanel`) lists, runs and accepts the tests.
  """

  # async: false — the module-level Logger override below is process-global.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTests

  @notify_timeout 5_000

  setup do
    for module <- [AlterneraProxyWeb.PipelinesLive.TestsPanel] do
      Logger.put_module_level(module, :warning)
      on_exit(fn -> Logger.delete_module_level(module) end)
    end

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    {:ok, tenant: tenant, admin: MaskingFixtures.member(tenant, "tenant_admin")}
  end

  defp add_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "parts.example",
          priority: 100,
          implementation: [%{"id" => "up", "type" => "upstream"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp set_header(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp exchange(tenant, pipeline, attrs \\ %{}) do
    ListFixtures.create_http_exchange(
      tenant,
      Map.merge(
        %{
          url: "http://parts.example/parts/1",
          direction: :reverse,
          request_headers: %{"accept" => "application/json"},
          status_code: 200,
          upstream: "called",
          applied_pipeline_ids: [pipeline.id],
          response_headers: %{"content-type" => "application/json", "x-part" => "1"},
          original_response: %{"headers" => %{"content-type" => "application/json"}},
          response_storage_type: :inline_text,
          response_text_body: ~s({"partNo":"100000001D"}),
          response_body_size: 23
        },
        attrs
      )
    )
  end

  defp link_exchange(pipeline, exchange) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{source_exchange_id: exchange.id})
    |> Ash.update!(authorize?: false, tenant: pipeline.tenant_id)
  end

  describe "a tenant admin" do
    setup %{conn: conn, tenant: tenant, admin: admin} do
      pipeline = add_pipeline(tenant, %{after: [set_header("tag", "X-Part", "1")]})
      ex = exchange(tenant, pipeline)
      {:ok, test} = PipelineTests.save_from_exchange(ex.id, pipeline.id, admin, tenant.id)
      {:ok, conn: log_in_user(conn, admin), pipeline: pipeline, saved: test, exchange: ex}
    end

    test "saves the preview's exchange as a test of this pipeline", ctx do
      link_exchange(ctx.pipeline, ctx.exchange)

      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

      view |> element("#pipeline-preview-save-test") |> render_click()

      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)
      assert has_element?(view, "#pipeline-tests")

      assert [_, _] =
               Ash.read!(PipelineTest, tenant: ctx.tenant.id, authorize?: false)
    end
  end
end
