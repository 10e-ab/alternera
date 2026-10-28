defmodule AlterneraProxyWeb.ExecutionsRowExpansionTest do
  @moduledoc """
  The two Executions lists (Tests page and Pipelines page) round-trip their expanded
  rows through the URL, like every other list in the app.

  The Pipelines one additionally needed its table switched to server-driven
  expansion: rendered without `expanded_ids`, the client-side RowExpander hook
  owns the row and the server's restored state can never reach the markup, so
  expansion dies on every re-render.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "exec#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  describe "Pipelines → Executions" do
    test "expanding a row patches the URL and a reload restores it", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      execution = pipeline_execution(tenant, user)

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions&time_range=60")
      assert_row_rendered(view, execution.id)

      view
      |> element("#pipeline-executions-tab [data-row-id='#{execution.id}'] .main-row-content")
      |> render_click()

      assert has_element?(view, "[data-row-id='#{execution.id}'][data-expanded]"),
             "row did not expand server-side — is `expanded_ids` passed to the table?"

      path = assert_patch(view)
      assert path =~ "pipelines_exec_expanded=#{short_id(execution.id)}"

      {:ok, view2, _html} = live(conn, path)
      assert_row_rendered(view2, execution.id)

      assert has_element?(view2, "[data-row-id='#{execution.id}'][data-expanded]"),
             "the expanded execution should come back after a reload"
    end

    test "collapsing drops the id from the URL again", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      execution = pipeline_execution(tenant, user)

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions&time_range=60")
      assert_row_rendered(view, execution.id)

      row = "#pipeline-executions-tab [data-row-id='#{execution.id}'] .main-row-content"

      view |> element(row) |> render_click()
      assert assert_patch(view) =~ "pipelines_exec_expanded="

      view |> element(row) |> render_click()
      refute assert_patch(view) =~ "pipelines_exec_expanded"
      refute has_element?(view, "[data-row-id='#{execution.id}'][data-expanded]")
    end
  end

  # The URL carries only the last 12 hex characters of a row id — enough to tell
  # the loaded page's rows apart. Spelled out here rather than called from
  # ExpansionIds so the assertion checks the rule instead of mirroring it.
  defp short_id(id), do: id |> to_string() |> String.slice(-12, 12)

  defp pipeline_execution(tenant, user) do
    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Exec Pipeline",
        host_pattern: "exec.example.com",
        priority: 10
      })

    AlterneraProxy.Pipelines.PipelineExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        method: "GET",
        original_url: "https://exec.example.com/api",
        conditions_matched: true,
        execution_time_us: 1200,
        success: true
      },
      actor: user
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp assert_row_rendered(view, id, tries \\ 50) do
    if render(view) =~ "data-row-id=\"#{id}\"" do
      :ok
    else
      if tries == 0 do
        flunk("row #{id} never appeared")
      else
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)
      end
    end
  end
end
