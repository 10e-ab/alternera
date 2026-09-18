defmodule ReactiveProxyWeb.TenantShow.VariablesDeleteOnlyTest do
  @moduledoc """
  Variables and environments block deleting a tenant, and a move back to the
  free-tier default is never gated. So once licensing stops covering
  `:variables`, the Variables tab stays for as long as the tenant holds
  either kind of row — in a delete-only mode: the lists and their delete
  buttons, a notice, no values, and nothing that creates or edits. With no
  rows left the tab is hidden and its URL id lands on the default tab.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Testing.{Environment, Variable}

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=variables"

  # Scoped to this test process and the LiveView it spawns.
  defp put_variables_feature(enabled) do
    global = Application.get_env(:reactive_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :variables, enabled))
  end

  defp create_environment(tenant, attrs \\ %{}) do
    defaults = %{tenant_id: tenant.id, name: "Environment #{System.unique_integer([:positive])}"}

    Environment
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_variable(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      key: "VAR_#{System.unique_integer([:positive])}",
      value: "plain-value",
      is_global: true
    }

    Variable
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp variables(tenant), do: Ash.read!(Variable, tenant: tenant.id, authorize?: false)
  defp environments(tenant), do: Ash.read!(Environment, tenant: tenant.id, authorize?: false)

  describe "unlicensed with rows left" do
    test "the tab stays, delete-only, and shows no values", %{conn: conn, tenant: tenant} do
      env = create_environment(tenant, %{name: "Lapsed Env"})
      global = create_variable(tenant, %{key: "LAPSED_GLOBAL", value: "visible-no-more"})

      scoped =
        create_variable(tenant, %{
          key: "LAPSED_SCOPED",
          value: "hunter2-secret",
          is_secret: true,
          is_global: false,
          environment_id: env.id
        })

      put_variables_feature(false)

      {:ok, view, html} = live(conn, tab_path(tenant))

      assert has_element?(view, "button[data-tab-item]", "Variables")
      assert has_element?(view, "#variables-delete-only-notice")
      assert has_element?(view, "#environment-#{env.id}", "Lapsed Env")
      assert has_element?(view, "#global-variables-table", "LAPSED_GLOBAL")
      assert has_element?(view, "#env-variables-table", "LAPSED_SCOPED")

      # No value, secret or not, reaches the page.
      refute html =~ "visible-no-more"
      refute html =~ "hunter2-secret"
      refute render(view) =~ "visible-no-more"

      # Everything that creates or edits is gone...
      refute has_element?(view, "#new-environment")
      refute has_element?(view, "#new-global-variable")
      refute has_element?(view, "#new-env-variable")
      refute has_element?(view, "#edit-environment-#{env.id}")
      refute has_element?(view, "#edit-variable-#{global.id}")
      refute has_element?(view, "#edit-variable-#{scoped.id}")
      refute has_element?(view, "#environment-form")
      refute has_element?(view, "#variable-form")

      # ...and the deletes stay.
      assert has_element?(view, "#delete-environment-#{env.id}")
      assert has_element?(view, "#delete-variable-#{global.id}")
      assert has_element?(view, "#delete-variable-#{scoped.id}")
    end

    test "hand-sent creates and edits are refused", %{conn: conn, tenant: tenant} do
      env = create_environment(tenant, %{name: "Untouched Env"})
      var = create_variable(tenant, %{key: "UNTOUCHED", value: "before"})
      put_variables_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))
      component = with_target(view, "#variables-tab")

      render_click(component, "show_create_environment_modal", %{})
      render_click(component, "edit_environment", %{"id" => env.id})
      render_click(component, "show_create_variable_modal", %{"is-global" => "true"})
      render_click(component, "edit_variable", %{"id" => var.id})
      refute has_element?(view, "#environment-form")
      refute has_element?(view, "#variable-form")

      render_submit(component, "save_environment", %{
        "environment_form" => %{
          "name" => "Sneaked Env",
          "description" => "",
          "color" => "#000000"
        }
      })

      render_submit(component, "save_variable", %{
        "variable_form" => %{
          "key" => "SNEAKED",
          "value" => "v",
          "description" => "",
          "is_secret" => "false",
          "is_global" => "true",
          "environment_id" => ""
        }
      })

      assert [%{name: "Untouched Env"}] = environments(tenant)
      assert [%{key: "UNTOUCHED", value: "before"}] = variables(tenant)
    end

    test "a variable can be deleted, and the tab stays while another row is left", %{
      conn: conn,
      tenant: tenant
    } do
      doomed = create_variable(tenant, %{key: "DOOMED"})
      kept = create_variable(tenant, %{key: "KEPT"})
      put_variables_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      view |> element("#delete-variable-#{doomed.id}") |> render_click()

      assert [%{key: "KEPT"}] = variables(tenant)
      refute has_element?(view, "#delete-variable-#{doomed.id}")
      assert has_element?(view, "#delete-variable-#{kept.id}")
      assert has_element?(view, "button[data-tab-item]", "Variables")
    end

    test "deleting an environment takes its variables with it", %{conn: conn, tenant: tenant} do
      env = create_environment(tenant)
      create_variable(tenant, %{key: "SCOPED", is_global: false, environment_id: env.id})
      kept = create_variable(tenant, %{key: "GLOBAL_KEPT"})
      put_variables_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      view |> element("#delete-environment-#{env.id}") |> render_click()

      assert environments(tenant) == []
      assert [%{key: "GLOBAL_KEPT"}] = variables(tenant)
      assert has_element?(view, "#delete-variable-#{kept.id}")
    end

    test "deleting the last row hides the tab and moves to the default tab", %{
      conn: conn,
      tenant: tenant
    } do
      env = create_environment(tenant)
      put_variables_feature(false)

      {:ok, view, _html} = live(conn, tab_path(tenant))
      assert has_element?(view, "button[data-tab-item]", "Variables")

      view |> element("#delete-environment-#{env.id}") |> render_click()

      assert environments(tenant) == []
      path = assert_patch(view)
      assert path =~ "tenants_tab=settings"
      refute has_element?(view, "button[data-tab-item]", "Variables")
      assert has_element?(view, "#settings-tab")
    end
  end

  describe "unlicensed with no rows" do
    test "the tab is hidden and its URL id lands on the default tab", %{
      conn: conn,
      tenant: tenant
    } do
      put_variables_feature(false)

      assert {:error, {:live_redirect, %{to: to}}} = live(conn, tab_path(tenant))
      assert to =~ "tenants_tab=settings"

      {:ok, view, _html} = live(conn, to)
      refute has_element?(view, "button[data-tab-item]", "Variables")
      refute has_element?(view, "#variables-delete-only-notice")
      assert has_element?(view, "#settings-tab")
    end
  end

  describe "licensed" do
    test "the tab is unchanged", %{conn: conn, tenant: tenant} do
      env = create_environment(tenant)
      var = create_variable(tenant, %{key: "SHOWN", value: "shown-value"})
      put_variables_feature(true)

      {:ok, view, _html} = live(conn, tab_path(tenant))

      refute has_element?(view, "#variables-delete-only-notice")
      assert has_element?(view, "#global-variables-table", "shown-value")
      assert has_element?(view, "#new-environment")
      assert has_element?(view, "#new-global-variable")
      assert has_element?(view, "#new-env-variable")
      assert has_element?(view, "#edit-environment-#{env.id}")
      assert has_element?(view, "#edit-variable-#{var.id}")
      assert has_element?(view, "#delete-variable-#{var.id}")
    end
  end
end
