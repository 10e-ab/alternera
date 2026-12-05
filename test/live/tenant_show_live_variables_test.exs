defmodule AlterneraWeb.TenantShowLiveVariablesTest do
  @moduledoc """
  Tests for the Variables tab in Tenant Settings: one table, a row per key,
  a Global column, then a column per environment in the tenant's order.
  Covers variable CRUD on global and environment cells.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Licensing
  alias Alternera.Testing.{Environment, Variable}

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    user =
      create_user(%{
        email: "var-test-#{unique_id}@test.com",
        name: "Var Test User #{unique_id}",
        current_tenant_id: tenant.id
      })

    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: true, variables: true})
    )

    # Create a default environment
    {:ok, environment} = create_environment(tenant, %{name: "Default"})

    {:ok, user: user, tenant: tenant, environment: environment}
  end

  describe "global variables" do
    test "the table has a Global column", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "#variables-table #variables-column-global", "Global")
    end

    test "displays an empty state", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "#variables-empty", "No variables")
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

  describe "environment columns" do
    test "a variable of an environment shows in its column", %{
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

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "#variable-cell-ENV_VAR-#{env.id}", "env-specific-value")
      # Nothing sets it globally.
      assert has_element?(view, "#variable-cell-ENV_VAR-global", "Not set")
    end

    test "a key set globally and in QA shows both values", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, qa} = create_environment(tenant, %{name: "QA"})
      {:ok, _} = create_variable(tenant, %{key: "BOTH", value: "global-val", is_global: true})

      {:ok, _} =
        create_variable(tenant, %{
          key: "BOTH",
          value: "qa-val",
          is_global: false,
          environment_id: qa.id
        })

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "#variable-cell-BOTH-global", "global-val")
      assert has_element?(view, "#variable-cell-BOTH-#{qa.id}", "qa-val")
      refute has_element?(view, "#variable-cell-BOTH-#{qa.id}", "global-val")
      # One row for the key, not one per variable.
      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#variable-row-BOTH")

      assert Enum.count(rows) == 1
    end

    test "a QA cell without its own value says it uses Global", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, qa} = create_environment(tenant, %{name: "QA"})

      {:ok, _} =
        create_variable(tenant, %{key: "INHERITED", value: "from-global", is_global: true})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "#variable-cell-INHERITED-#{qa.id}", "uses Global")
      refute has_element?(view, "#variable-cell-INHERITED-#{qa.id}", "from-global")
      refute has_element?(view, "#variable-cell-INHERITED-#{qa.id} [phx-click='delete_variable']")
    end

    test "clicking an empty QA cell creates that key in QA", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, qa} = create_environment(tenant, %{name: "QA"})

      {:ok, _} =
        create_variable(tenant, %{
          key: "TOKEN",
          value: "global-secret",
          is_global: true,
          is_secret: true
        })

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      view |> element("#new-variable-TOKEN-#{qa.id}") |> render_click()

      # The dialog targets the key in QA, secret like the global one.
      assert has_element?(view, "#variable-form input[name='variable_form[key]'][value='TOKEN']")
      assert has_element?(view, "#variable-form-column", "QA")

      assert has_element?(
               view,
               "#variable-form input[name='variable_form[environment_id]'][value='#{qa.id}']"
             )

      assert has_element?(view, "#variable-form input[name='variable_form[is_secret]'][checked]")

      view
      |> form("#variable-form", %{"variable_form" => %{"value" => "qa-secret"}})
      |> render_submit()

      [var] =
        Variable
        |> Ash.Query.filter(key == "TOKEN" and environment_id == ^qa.id)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      refute var.is_global
      assert var.is_secret
      assert has_element?(view, "#variable-cell-TOKEN-#{qa.id} #edit-variable-#{var.id}")
      refute has_element?(view, "#variable-cell-TOKEN-#{qa.id}", "uses Global")
    end

    test "clicking a cell with its own variable edits it", %{
      conn: conn,
      user: user,
      tenant: tenant,
      environment: env
    } do
      {:ok, var} =
        create_variable(tenant, %{
          key: "HOST",
          value: "old-host",
          is_global: false,
          environment_id: env.id
        })

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      view |> element("#variable-cell-HOST-#{env.id} #edit-variable-#{var.id}") |> render_click()
      assert has_element?(view, "#variable-modal", "Edit Variable")

      view
      |> form("#variable-form", %{"variable_form" => %{"value" => "new-host"}})
      |> render_submit()

      assert has_element?(view, "#variable-cell-HOST-#{env.id}", "new-host")
      updated = Ash.get!(Variable, var.id, authorize?: false, tenant: tenant.id)
      assert updated.environment_id == env.id
    end

    test "deleting an environment's variable falls back to Global", %{
      conn: conn,
      user: user,
      tenant: tenant,
      environment: env
    } do
      {:ok, _} = create_variable(tenant, %{key: "FALLBACK", value: "g", is_global: true})

      {:ok, var} =
        create_variable(tenant, %{
          key: "FALLBACK",
          value: "e",
          is_global: false,
          environment_id: env.id
        })

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      view |> element("#delete-variable-#{var.id}") |> render_click()

      assert has_element?(view, "#variable-cell-FALLBACK-#{env.id}", "uses Global")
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

  describe "pagination by key" do
    # The control used to be gated in the template on a hardcoded
    # `total_count > 10`; it is now driven by the page count the shared
    # `AlterneraWeb.Live.Shared.Pagination` helper computes.

    test "a table that exactly fills one page renders no pagination control", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      keys = create_global_variables(tenant, 10)

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert length(keys_shown(html, keys)) == 10
      refute has_element?(view, "button[phx-click='variables_page']")
    end

    test "a key set in several columns is one row on a page", %{
      conn: conn,
      user: user,
      tenant: tenant,
      environment: env
    } do
      keys = create_global_variables(tenant, 10)

      Enum.each(keys, fn key ->
        {:ok, _} =
          create_variable(tenant, %{key: key, is_global: false, environment_id: env.id})
      end)

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert length(keys_shown(html, keys)) == 10
      refute has_element?(view, "button[phx-click='variables_page']")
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

      assert has_element?(view, "button[phx-click='variables_page'][phx-value-page='2']")

      second_page =
        view
        |> element("button[phx-click='variables_page'][phx-value-page='2']")
        |> render_click()
        |> keys_shown(keys)

      # The one variable the first page could not hold, and no other.
      assert length(second_page) == 1
      assert MapSet.new(first_page ++ second_page) == MapSet.new(keys)
    end
  end

  describe "environment columns header" do
    # The environments are managed on their own page (EnvironmentsTab); here
    # each is a column of the table.

    test "has a column per environment, in the tenant's order", %{
      conn: conn,
      user: user,
      tenant: tenant,
      environment: default
    } do
      names = create_environments(tenant, 3)

      ids =
        Enum.map(Environment.by_tenant!(tenant.id, authorize?: false, tenant: tenant.id), & &1.id)

      # Put the last one right after Saved, which stays first: the columns
      # must follow position, not name.
      [saved | rest] = ids

      {:ok, _} =
        Environment.reorder([saved, List.last(rest) | Enum.drop(rest, -1)],
          tenant: tenant.id,
          authorize?: false
        )

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      columns =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#variables-table thead th")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      assert columns ==
               ["Key", "Global", "Saved", List.last(names), default.name | Enum.drop(names, -1)]
    end

    test "with only Saved it links to the Environments page", %{
      conn: conn,
      user: user,
      tenant: tenant,
      environment: default
    } do
      :ok = Ash.destroy!(default, authorize?: false, tenant: tenant.id)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "#no-environments")

      assert has_element?(
               view,
               "#environments-page-link[href='/tenants/#{tenant.id}?tenants_tab=environments']"
             )

      refute has_element?(view, "#variables-column-#{default.id}")
    end

    test "only the Global column shows while environments are unlicensed", %{
      conn: conn,
      user: user,
      tenant: tenant,
      environment: env
    } do
      {:ok, _} = create_variable(tenant, %{key: "GLOBAL_ONE", value: "g1", is_global: true})

      {:ok, _} =
        create_variable(tenant, %{
          key: "ENV_ONLY",
          value: "hidden-env-value",
          is_global: false,
          environment_id: env.id
        })

      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), %{
          environments: false,
          variables: true
        })
      )

      conn = log_in_user(conn, user)
      {:ok, view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "#variables-column-global")
      refute has_element?(view, "#variables-column-#{env.id}")
      assert has_element?(view, "#variable-cell-GLOBAL_ONE-global", "g1")
      refute has_element?(view, "#variable-cell-GLOBAL_ONE-#{env.id}")
      # An environment's variable adds no row while its column is hidden.
      refute has_element?(view, "#variable-row-ENV_ONLY")
      refute html =~ "hidden-env-value"
      refute has_element?(view, "#no-environments")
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
end
