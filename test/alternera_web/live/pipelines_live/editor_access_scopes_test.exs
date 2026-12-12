defmodule AlterneraWeb.PipelinesLive.EditorAccessScopesTest do
  @moduledoc """
  The Scopes field of a pipeline's access block (`access_scopes`,
  `Editor.AccessFields`): typed space- or comma-separated in the Details
  column and in the flow's pipeline settings, kept by an unrelated save, and
  named in the pipelines list's access pill.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "access-scopes-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, attrs \\ %{}) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "Scopes #{System.unique_integer([:positive])}",
            host_pattern: "scopes-#{System.unique_integer([:positive])}.example.com",
            priority: 50,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          attrs
        ),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    pipeline
  end

  defp stored(pipeline),
    do: Ash.get!(Pipeline, pipeline.id, tenant: pipeline.tenant_id, authorize?: false)

  defp save(view, pipeline, extra) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" =>
        Map.merge(
          %{"name" => pipeline.name, "host_pattern" => pipeline.host_pattern, "priority" => "50"},
          extra
        )
    })
    |> render_submit()
  end

  defp open_flow(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})
    view
  end

  defp draft_document(pipeline) do
    pipeline.tenant_id
    |> Sessions.key(:pipeline, pipeline.id)
    |> Sessions.lookup()
    |> Session.snapshot()
    |> Map.fetch!(:document)
  end

  test "parse_scopes/1 splits on spaces and commas and keeps case" do
    assert AccessFields.parse_scopes(" orders:read,Orders:Write  orders:read ,,") ==
             ["orders:read", "Orders:Write"]

    assert AccessFields.parse_scopes(["a", "", " b "]) == ["a", "b"]
    assert AccessFields.parse_scopes(nil) == []
  end

  describe "the editor's Details column" do
    test "shows the stored scopes with a hint", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{access_scopes: ["orders:read", "orders:write"]})
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      assert has_element?(
               view,
               "#pipeline_access_scopes[value='orders:read orders:write']:not([disabled])"
             )

      assert has_element?(view, "#pipeline_access_scopes-hint", "every scope listed")
      assert has_element?(view, "#pipeline_access_scopes-hint", "JWT")
    end

    test "typed scopes are saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      view
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{"access_scopes" => "orders:read, orders:write"}
      })
      |> render_change()

      assert has_element?(view, "#pipeline_access_scopes[value='orders:read orders:write']")

      _ = render(view)
      assert has_element?(view, "#editing-draft-changes", "Access scopes")

      save(view, pipeline, %{"access_scopes" => "orders:read orders:write"})

      assert stored(pipeline).access_scopes == ["orders:read", "orders:write"]
    end

    test "a scope with a quote is shown as an error", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"access_scopes" => ~s(ok bad"one)}})
      |> render_change()

      assert has_element?(view, "#pipeline-access-error", "Scopes:")
    end

    test "an unrelated save keeps the scopes", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{access_scopes: ["orders:read"]})
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      save(view, pipeline, %{"name" => "Renamed with scopes"})

      stored = stored(pipeline)
      assert stored.name == "Renamed with scopes"
      assert stored.access_scopes == ["orders:read"]
    end
  end

  describe "the flow's pipeline settings" do
    test "typed scopes go into the draft and are saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      view = open_flow(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-pipeline_access_scopes")

      view
      |> element("#pipeline-flow-pipeline-access-form")
      |> render_change(%{
        "_target" => ["pipeline", "access_scopes"],
        "pipeline" => %{"access_scopes" => "orders:read,orders:write"}
      })

      assert draft_document(pipeline)["access_scopes"] == ["orders:read", "orders:write"]

      view |> element("#pipeline-flow-edit-save") |> render_click()

      assert stored(pipeline).access_scopes == ["orders:read", "orders:write"]
    end
  end

  test "the pipelines list's access pill names the scopes", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{access_scopes: ["orders:read"]})

    {:ok, view, _html} = live(conn, ~p"/pipelines?pipelines_view=table")

    assert has_element?(
             view,
             "#pipeline-access-#{pipeline.id}[title*='signed-in clients carrying the scopes orders:read']"
           )
  end
end
