defmodule AlterneraProxyWeb.PipelinesLive.CompileButtonTest do
  # Now uses test instance isolation - can run async
  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  describe "pipelines compile button functionality" do
    setup %{conn: conn} do
      # Create test tenant and admin user
      tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

      admin_user =
        create_user(%{
          email: "admin_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id,
          role: :tenant_admin
        })

      # Create a few test pipelines
      pipeline1 =
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Test Pipeline 1",
          host_pattern: "api.example.com",
          enabled: true,
          priority: 10,
          conditions: [
            %{"type" => "method", "value" => "GET"}
          ]
        })

      pipeline2 =
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Test Pipeline 2",
          host_pattern: "*.staging.com",
          enabled: true,
          priority: 20,
          conditions: [
            %{"type" => "path", "pattern" => "/api/*", "match_type" => "glob"}
          ]
        })

      conn = log_in_user(conn, admin_user)

      {:ok,
       conn: conn,
       tenant: tenant,
       admin_user: admin_user,
       pipeline1: pipeline1,
       pipeline2: pipeline2}
    end

    test "displays compile button for users", %{conn: conn} do
      {:ok, view, html} = live(conn, "/pipelines")

      # Should display the compile button (shown to all users, permission checked on click)
      assert has_element?(view, "#compile-pipelines-button")
      assert html =~ "Compile Pipelines"
      # Button opens modal first, then compile_pipelines is in the modal
      assert html =~ "phx-click=\"show_compile_modal\""
    end

    test "compile button is enabled when pipelines exist", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/pipelines")

      # Button should be enabled when pipelines exist
      _compile_button = element(view, "#compile-pipelines-button")
      refute has_element?(view, "#compile-pipelines-button[disabled]")
      assert has_element?(view, "#compile-pipelines-button:not([disabled])")
    end

    test "compile button is disabled when no enabled pipelines exist", %{
      conn: conn,
      pipeline1: pipeline1,
      pipeline2: pipeline2,
      tenant: tenant
    } do
      # Disable all pipelines
      pipeline1
      |> Ash.Changeset.for_update(:update, %{enabled: false},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      pipeline2
      |> Ash.Changeset.for_update(:update, %{enabled: false},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/pipelines")

      # Button should be disabled when no enabled pipelines exist
      assert has_element?(view, "#compile-pipelines-button[disabled]")
    end

    test "clicking compile button opens compile modal", %{conn: conn} do
      {:ok, view, html} = live(conn, "/pipelines")
      refute html =~ "Compilation Options"

      view
      |> element("#compile-pipelines-button")
      |> render_click()

      assert render(view) =~ "Compilation Options"
    end
  end
end
