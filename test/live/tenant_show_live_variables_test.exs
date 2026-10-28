defmodule AlterneraProxyWeb.TenantShowLiveVariablesTest do
  @moduledoc """
  Tests for the Variables section in Tenant Settings.
  Tests variable CRUD operations including global and environment-specific variables.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.{Environment, Variable}

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    user =
      create_user(%{
        email: "var-test-#{unique_id}@test.com",
        name: "Var Test User #{unique_id}",
        current_tenant_id: tenant.id
      })

    # Create a default environment
    {:ok, environment} = create_environment(tenant, %{name: "Default"})

    {:ok, user: user, tenant: tenant, environment: environment}
  end

  describe "global variables section" do
    test "shows global variables section", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "Global Variables"
    end

    test "displays empty state for global variables", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "No variables" or html =~ "Add your first"
    end

    test "displays existing global variables", %{conn: conn, user: user, tenant: tenant} do
      {:ok, _var} =
        create_variable(tenant, %{
          key: "BASE_URL",
          value: "https://api.example.com",
          is_global: true
        })

      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "BASE_URL"
      assert html =~ "https://api.example.com"
    end

    test "creates a new global variable", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open modal for global variable
      view
      |> element("button[phx-click='show_create_variable_modal'][phx-value-is-global='true']")
      |> render_click()

      # Submit form
      html =
        view
        |> form("form[phx-submit='save_variable']", %{
          "variable_form" => %{
            "key" => "API_ENDPOINT",
            "value" => "https://api.test.com",
            "description" => "Main API endpoint"
          }
        })
        |> render_submit()

      assert html =~ "API_ENDPOINT"
      assert html =~ "https://api.test.com"
    end
  end

  describe "secret variables" do
    test "masks secret variable values in display", %{conn: conn, user: user, tenant: tenant} do
      {:ok, _var} =
        create_variable(tenant, %{
          key: "API_SECRET",
          value: "super-secret-value",
          is_secret: true,
          is_global: true
        })

      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "API_SECRET"
      # Secret value should be masked
      assert html =~ "••••••••"
      refute html =~ "super-secret-value"
    end

    test "creates a secret variable", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open modal for global variable
      view
      |> element("button[phx-click='show_create_variable_modal'][phx-value-is-global='true']")
      |> render_click()

      # Submit form with is_secret checked
      html =
        view
        |> form("form[phx-submit='save_variable']", %{
          "variable_form" => %{
            "key" => "CLIENT_SECRET",
            "value" => "my-client-secret",
            "is_secret" => "true"
          }
        })
        |> render_submit()

      assert html =~ "CLIENT_SECRET"
      # Should be masked
      assert html =~ "••••••••"
      refute html =~ "my-client-secret"
    end
  end

  describe "environment-specific variables" do
    test "displays variables for the selected environment", %{
      conn: conn,
      user: user,
      tenant: tenant,
      environment: env
    } do
      {:ok, _var} =
        create_variable(tenant, %{
          key: "ENV_VAR",
          value: "env-specific-value",
          is_global: false,
          environment_id: env.id
        })

      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert html =~ "ENV_VAR"
      assert html =~ "env-specific-value"
    end

    test "creates environment-specific variable", %{
      conn: conn,
      user: user,
      tenant: tenant,
      environment: env
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open modal for environment variable
      view
      |> element(
        "button[phx-click='show_create_variable_modal'][phx-value-environment-id='#{env.id}']"
      )
      |> render_click()

      # Submit form
      html =
        view
        |> form("form[phx-submit='save_variable']", %{
          "variable_form" => %{
            "key" => "DB_HOST",
            "value" => "localhost:5432"
          }
        })
        |> render_submit()

      assert html =~ "DB_HOST"
      assert html =~ "localhost:5432"
    end
  end

  describe "variable editing" do
    test "opens edit modal for existing variable", %{conn: conn, user: user, tenant: tenant} do
      {:ok, var} =
        create_variable(tenant, %{
          key: "EDIT_ME",
          value: "original-value",
          is_global: true
        })

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      html =
        view
        |> element("button[phx-click='edit_variable'][phx-value-id='#{var.id}']")
        |> render_click()

      assert html =~ "Edit Variable"
      assert html =~ "EDIT_ME"
    end

    test "updates variable key and value", %{conn: conn, user: user, tenant: tenant} do
      {:ok, var} =
        create_variable(tenant, %{
          key: "OLD_KEY",
          value: "old-value",
          is_global: true
        })

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open edit modal
      view
      |> element("button[phx-click='edit_variable'][phx-value-id='#{var.id}']")
      |> render_click()

      # Submit updated form
      html =
        view
        |> form("form[phx-submit='save_variable']", %{
          "variable_form" => %{
            "key" => "NEW_KEY",
            "value" => "new-value"
          }
        })
        |> render_submit()

      assert html =~ "NEW_KEY"
      assert html =~ "new-value"
      refute html =~ "OLD_KEY"
    end

    test "does not expose secret value when editing", %{conn: conn, user: user, tenant: tenant} do
      {:ok, var} =
        create_variable(tenant, %{
          key: "SECRET_KEY",
          value: "actual-secret",
          is_secret: true,
          is_global: true
        })

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      html =
        view
        |> element("button[phx-click='edit_variable'][phx-value-id='#{var.id}']")
        |> render_click()

      # The actual secret should not appear in the form
      refute html =~ "actual-secret"
    end
  end

  describe "variable deletion" do
    test "deletes a variable", %{conn: conn, user: user, tenant: tenant} do
      {:ok, var} =
        create_variable(tenant, %{
          key: "DELETE_ME",
          value: "to-be-deleted",
          is_global: true
        })

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      html =
        view
        |> element("button[phx-click='delete_variable'][phx-value-id='#{var.id}']")
        |> render_click()

      refute html =~ "DELETE_ME"
    end
  end

  describe "variable validation" do
    test "validates required key field", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open modal
      view
      |> element("button[phx-click='show_create_variable_modal'][phx-value-is-global='true']")
      |> render_click()

      # Submit with empty key
      html =
        view
        |> form("form[phx-submit='save_variable']", %{
          "variable_form" => %{
            "key" => "",
            "value" => "some-value"
          }
        })
        |> render_submit()

      # Should show validation error
      assert html =~ "required" or html =~ "can't be blank" or
               has_element?(view, "form[phx-submit='save_variable']")
    end

    test "validates unique key within scope", %{conn: conn, user: user, tenant: tenant} do
      # Create existing variable
      {:ok, _var} =
        create_variable(tenant, %{
          key: "DUPLICATE_KEY",
          value: "first-value",
          is_global: true
        })

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Open modal
      view
      |> element("button[phx-click='show_create_variable_modal'][phx-value-is-global='true']")
      |> render_click()

      # Try to create duplicate
      html =
        view
        |> form("form[phx-submit='save_variable']", %{
          "variable_form" => %{
            "key" => "DUPLICATE_KEY",
            "value" => "second-value"
          }
        })
        |> render_submit()

      # Should show duplicate error or prevent creation
      assert html =~ "already" or html =~ "unique" or html =~ "duplicate" or
               has_element?(view, "form[phx-submit='save_variable']")
    end

    test "allows same key in different environments", %{
      conn: _conn,
      user: _user,
      tenant: tenant,
      environment: env1
    } do
      # Create second environment
      {:ok, env2} = create_environment(tenant, %{name: "Production"})

      # Create variable in first environment
      {:ok, _var1} =
        create_variable(tenant, %{
          key: "SHARED_KEY",
          value: "dev-value",
          is_global: false,
          environment_id: env1.id
        })

      # Create variable with same key in second environment
      {:ok, var2} =
        create_variable(tenant, %{
          key: "SHARED_KEY",
          value: "prod-value",
          is_global: false,
          environment_id: env2.id
        })

      # Both should exist
      assert var2.key == "SHARED_KEY"
    end
  end

  describe "global variables pagination" do
    # The control used to be gated in the template on a hardcoded
    # `total_count > 10`; it is now driven by the page count the shared
    # `AlterneraProxyWeb.Live.Shared.Pagination` helper computes.

    test "a table that exactly fills one page renders no pagination control", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      keys = create_global_variables(tenant, 10)

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert length(keys_shown(html, keys)) == 10
      refute has_element?(view, "button[phx-click='global_variables_page']")
    end

    test "one row past a full page opens a second page holding it", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      keys = create_global_variables(tenant, 11)

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      first_page = keys_shown(html, keys)
      assert length(first_page) == 10

      assert has_element?(view, "button[phx-click='global_variables_page'][phx-value-page='2']")

      second_page =
        view
        |> element("button[phx-click='global_variables_page'][phx-value-page='2']")
        |> render_click()
        |> keys_shown(keys)

      # The one variable the first page could not hold, and no other.
      assert length(second_page) == 1
      assert MapSet.new(first_page ++ second_page) == MapSet.new(keys)
    end
  end

  describe "environments list pagination" do
    # The environments card list used to be an unpaginated stream, so a tenant
    # with many environments got an unbounded wall of cards. The selector strip
    # below it still has to offer EVERY environment, not just the visible page.

    test "a list that exactly fills one page renders no pagination control", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # The setup already created one environment, so add nine.
      create_environments(tenant, 9)

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert length(cards_shown(html)) == 10
      refute has_element?(view, "#environments-pagination")
    end

    test "one environment past a full page opens a second page holding it", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      create_environments(tenant, 10)

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "#environments-pagination")
      first_page = cards_shown(html)
      assert length(first_page) == 10

      second_page =
        view
        |> element("button[phx-click='environments_page'][phx-value-page='2']")
        |> render_click()
        |> cards_shown()

      assert length(second_page) == 1
      assert MapSet.new(first_page ++ second_page) |> MapSet.size() == 11
    end

    test "the selector still offers every environment, not just page 1", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      names = create_environments(tenant, 10)

      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      # Only ten cards render, but all eleven environments are selectable —
      # paginating the cards must not narrow the dropdown.
      assert length(cards_shown(html)) == 10

      selector =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#environment-selector")

      assert selector |> LazyHTML.query("option") |> Enum.count() == 11

      # Scoped to the select on purpose: every one of these names also appears
      # in the card list, so a whole-page search would pass even if the
      # dropdown had been narrowed to the visible page.
      selector_text = LazyHTML.text(selector)
      assert Enum.all?(names, &String.contains?(selector_text, &1))
    end

    test "picking an environment from the dropdown loads its variables", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, other_env} = create_environment(tenant, %{name: "PAGEENV other X"})

      {:ok, _var} =
        create_variable(tenant, %{
          key: "ONLY_IN_OTHER_ENV",
          environment_id: other_env.id,
          is_global: false
        })

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      refute html =~ "ONLY_IN_OTHER_ENV"

      html =
        view
        |> element("form[phx-change='select_env_tab']")
        |> render_change(%{"id" => other_env.id})

      assert html =~ "ONLY_IN_OTHER_ENV"
    end
  end

  # Helper functions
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

  defp create_variable(tenant, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      key: "VAR_#{System.unique_integer([:positive])}",
      value: "test-value"
    }

    attrs = Map.merge(default_attrs, attrs)

    Variable
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  # Keys end in a marker so "PAGEVAR_1_X" is never a substring of "PAGEVAR_10_X".
  defp create_global_variables(tenant, count) do
    Enum.map(1..count, fn n ->
      key = "PAGEVAR_#{n}_X"
      {:ok, _var} = create_variable(tenant, %{key: key, is_global: true})
      key
    end)
  end

  defp keys_shown(html, keys), do: Enum.filter(keys, &String.contains?(html, &1))

  # Names end in a marker so "PAGEENV 1 X" is never a substring of "PAGEENV 10 X".
  defp create_environments(tenant, count) do
    Enum.map(1..count, fn n ->
      name = "PAGEENV #{n} X"
      {:ok, _env} = create_environment(tenant, %{name: name})
      name
    end)
  end

  defp cards_shown(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#environments-list > div")
    |> LazyHTML.attribute("id")
  end
end
