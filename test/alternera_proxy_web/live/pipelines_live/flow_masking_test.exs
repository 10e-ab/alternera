defmodule AlterneraProxyWeb.PipelinesLive.FlowMaskingTest do
  @moduledoc """
  The flow view's Request end shows what goes into the pipeline on the
  preview exchange as a viewer may see it: the parameters a recorded Call
  passed are masked as the variables beside them are.

  async: false — the LiveView process reads the application-wide settings
  cache, not the per-test instance an async test gets, so the tenant's
  masking has to be in that one.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.SettingsCache

  @item "100000001"

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          host_pattern: "mask-#{tenant.id}.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  test "a call's parameters on the Request end are masked for a viewer", %{conn: conn} do
    tenant = create_tenant(%{mask_headers: ["item_number"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    callee =
      create_pipeline(tenant, %{
        name: "Part #{System.unique_integer([:positive])}",
        parameters: [%{"name" => "item_number", "required" => true, "type" => "text"}]
      })

    caller =
      create_pipeline(tenant, %{
        name: "Parts API #{System.unique_integer([:positive])}",
        priority: 50,
        implementation: [
          %{
            "id" => "get-part",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => callee.id,
              "inputs" => [%{"name" => "item_number", "value" => @item}]
            }
          }
        ]
      })

    exchange = create_http_exchange(tenant, %{url: "https://mask-#{tenant.id}.example.com/p"})

    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: caller.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: %{
        "steps" => [
          %{
            "id" => "get-part",
            "path" => "implementation/0",
            "plugin" => "call",
            "outcome" => "called",
            "summary" => %{"pipeline_id" => callee.id},
            "inputs" => %{"item_number" => @item},
            "calls" => [
              %{"id" => "upstream", "path" => "implementation/0", "outcome" => "applied"}
            ]
          }
        ]
      },
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)

    # A log viewer, who is not shown masked values (`create_user/1` makes a
    # tenant admin of anyone it gives a tenant).
    viewer =
      create_user(%{email: "flow-viewer-#{System.unique_integer([:positive])}@example.com"})

    create_membership(viewer, tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    {:ok, view, _html} =
      live(log_in_user(conn, viewer), ~p"/pipelines/#{callee}/flow?exchange=#{exchange.id}")

    view |> element("#pipeline-flow-mode [phx-value-tab='preview']") |> render_click()
    render_hook(view, "select_node", %{"path" => "request"})

    # Shown masked, and not as a field holding the value.
    assert has_element?(view, "#pipeline-flow-pipeline-preview-parameters", "item_number")
    refute has_element?(view, "#pipeline-flow-pipeline-preview-parameters", @item)
    assert has_element?(view, "p#pipeline-flow-pipeline-preview-param-item_number-value")
    refute has_element?(view, "input[name='inputs[call][item_number]']")
  end
end
