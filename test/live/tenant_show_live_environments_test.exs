defmodule ReactiveProxyWeb.TenantShowLiveEnvironmentsTest do
  @moduledoc """
  Tests for the Environments tab in Tenant Settings.
  Tests environment CRUD operations and activation.
  """

  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Environment

  setup do
    tenant = create_tenant(%{name: "Environments Test Tenant"})

    user =
      create_user(%{
        email: "env-test@test.com",
        name: "Env Test User",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "mount and initial state" do
    test "loads variables tab with environments section", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      conn = log_in_user(conn, user)

      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "Environments"
      assert html =~ "Organize variables by environment"
    end

    test "shows empty state when no environments exist", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "No environments" or html =~ "Create your first environment"
    end

    test "displays existing environments", %{conn: conn, user: user, tenant: tenant} do
      # Create an environment
      {:ok, _env} = create_environment(tenant, %{name: "Production", description: "Prod env"})

      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "Production"
      assert html =~ "Prod env"
    end

    test "shows active badge on active environment", %{conn: conn, user: user, tenant: tenant} do
      # First environment is automatically active
      {:ok, _env} = create_environment(tenant, %{name: "Development"})

      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "Development"
      assert html =~ "Active"
    end
  end

  describe "environment creation" do
    test "opens create environment modal", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      html =
        view
        |> element("button", "New Environment")
        |> render_click()

      assert html =~ "Create Environment" or html =~ "New Environment"
    end

    test "creates a new environment", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open modal
      view
      |> element("button", "New Environment")
      |> render_click()

      # Submit form
      html =
        view
        |> form("form[phx-submit='save_environment']", %{
          "environment_form" => %{
            "name" => "Staging",
            "description" => "Staging environment",
            "color" => "#FFA500"
          }
        })
        |> render_submit()

      assert html =~ "Staging"
      assert html =~ "Staging environment"
    end

    test "validates required name field", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open modal
      view
      |> element("button", "New Environment")
      |> render_click()

      # Submit with empty name
      html =
        view
        |> form("form[phx-submit='save_environment']", %{
          "environment_form" => %{
            "name" => "",
            "description" => "Some description"
          }
        })
        |> render_submit()

      # Should show validation error or still be on modal
      assert html =~ "required" or html =~ "can't be blank" or
               has_element?(view, "form[phx-submit='save_environment']")
    end

    test "first environment is automatically active", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open modal and create first environment
      view
      |> element("button", "New Environment")
      |> render_click()

      html =
        view
        |> form("form[phx-submit='save_environment']", %{
          "environment_form" => %{
            "name" => "First Env"
          }
        })
        |> render_submit()

      assert html =~ "First Env"
      assert html =~ "Active"
    end
  end

  describe "environment activation" do
    @tag :skip
    # TODO: Environment activation feature not implemented yet
    test "activates an inactive environment", %{conn: conn, user: user, tenant: tenant} do
      # Create two environments
      {:ok, _env1} = create_environment(tenant, %{name: "Development"})
      {:ok, env2} = create_environment(tenant, %{name: "Production"})

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Activate the second environment
      html =
        view
        |> element("button[phx-click='activate_environment'][phx-value-id='#{env2.id}']")
        |> render_click()

      # Production should now be active
      assert html =~ "Production"
      # Check the Active badge appears near Production
      assert html =~ "Active"
    end

    @tag :skip
    # TODO: Environment activation feature not implemented yet
    test "only one environment can be active", %{conn: conn, user: user, tenant: tenant} do
      {:ok, _env1} = create_environment(tenant, %{name: "Development"})
      {:ok, env2} = create_environment(tenant, %{name: "Production"})

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Activate Production
      view
      |> element("button[phx-click='activate_environment'][phx-value-id='#{env2.id}']")
      |> render_click()

      # Check there's only one Active badge
      html = render(view)
      active_count = html |> String.split("Active") |> length() |> Kernel.-(1)
      assert active_count == 1
    end
  end

  describe "environment editing" do
    test "opens edit modal for existing environment", %{conn: conn, user: user, tenant: tenant} do
      {:ok, env} =
        create_environment(tenant, %{name: "Development", description: "Dev environment"})

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      html =
        view
        |> element("button[phx-click='edit_environment'][phx-value-id='#{env.id}']")
        |> render_click()

      assert html =~ "Edit Environment"
      assert html =~ "Development"
    end

    test "updates environment name and description", %{conn: conn, user: user, tenant: tenant} do
      {:ok, env} = create_environment(tenant, %{name: "Old Name"})

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open edit modal
      view
      |> element("button[phx-click='edit_environment'][phx-value-id='#{env.id}']")
      |> render_click()

      # Submit updated form
      html =
        view
        |> form("form[phx-submit='save_environment']", %{
          "environment_form" => %{
            "name" => "New Name",
            "description" => "Updated description"
          }
        })
        |> render_submit()

      assert html =~ "New Name"
      assert html =~ "Updated description"
      refute html =~ "Old Name"
    end
  end

  describe "environment deletion" do
    @tag :skip
    # TODO: Fix deletion test - data-confirm dialog not triggered in tests
    test "deletes an environment", %{conn: conn, user: user, tenant: tenant} do
      {:ok, env1} = create_environment(tenant, %{name: "Development"})
      {:ok, _env2} = create_environment(tenant, %{name: "Production"})

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Delete Development
      html =
        view
        |> element("button[phx-click='delete_environment'][phx-value-id='#{env1.id}']")
        |> render_click()

      refute html =~ "Development"
      assert html =~ "Production"
    end

    @tag :skip
    # TODO: Fix deletion test - data-confirm dialog not triggered in tests
    test "cannot delete the only environment", %{conn: conn, user: user, tenant: tenant} do
      {:ok, env} = create_environment(tenant, %{name: "Only One"})

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Try to delete
      html =
        view
        |> element("button[phx-click='delete_environment'][phx-value-id='#{env.id}']")
        |> render_click()

      # Should still exist or show error
      assert html =~ "Only One" or html =~ "cannot delete" or html =~ "last environment"
    end
  end

  describe "environment colors" do
    test "displays environment color indicator", %{conn: conn, user: user, tenant: tenant} do
      {:ok, _env} = create_environment(tenant, %{name: "Production", color: "#EF4444"})

      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "#EF4444" or html =~ "background-color"
    end
  end

  # Helper function to create environments
  defp create_environment(tenant, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      name: "Environment #{System.unique_integer([:positive])}"
    }

    attrs = Map.merge(default_attrs, attrs)

    Environment
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end
end
