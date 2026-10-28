defmodule AlterneraProxyWeb.TenantShowLiveEnvironmentsTest do
  @moduledoc """
  Tests for the Environments tab in Tenant Settings.
  Tests environment CRUD operations and activation.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Environment

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    user =
      create_user(%{
        email: "env-test-#{unique_id}@test.com",
        name: "Env Test User #{unique_id}",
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

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "Environments"
      assert html =~ "Organize variables by environment"
    end

    test "shows empty state when no environments exist", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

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
