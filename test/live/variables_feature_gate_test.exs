defmodule ReactiveProxyWeb.VariablesFeatureGateTest do
  @moduledoc """
  Verifies the :variables licensing feature gates UI navigation, tab content,
  and Ash policy authorization end-to-end.

  The :features overrides are scoped to the test process (and the LiveView it
  spawns) via `Licensing.put_test_override/2`, so this stays `async: true`.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Testing.Variable
  require Ash.Query

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    user =
      create_user(%{
        email: "var-gate-#{unique_id}@test.com",
        name: "Var Gate User #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "with :variables feature disabled" do
    setup do
      Licensing.put_test_override(:features, %{variables: false})
    end

    test "Variables tab is hidden in tenant navigation", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")

      refute has_element?(view, "[phx-value-tab='variables']")
    end

    test "the tab's URL id lands on the default tab when no rows are left", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      conn = log_in_user(conn, user)

      assert {:error, {:live_redirect, %{to: to}}} =
               live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert to =~ "tenants_tab=settings"
    end

    test "with a variable left, the tab stays in delete-only mode and shows no value", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # A variable blocks deleting the tenant, so it must stay deletable after
      # the licence lapses: see
      # test/reactive_proxy_web/live/tenant_show/variables_delete_only_test.exs.
      {:ok, var} = create_variable(tenant, "BASE_URL", "https://api.example.com")

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      assert has_element?(view, "[phx-value-tab='variables']")
      assert has_element?(view, "#variables-delete-only-notice")
      assert has_element?(view, "#delete-variable-#{var.id}")
      refute has_element?(view, "#new-global-variable")
      refute render(view) =~ "https://api.example.com"
    end

    test "Ash Variable read filters all results for unauthorized actor", %{
      tenant: tenant,
      user: user
    } do
      {:ok, _var} = create_variable(tenant, "TEST_KEY", "x")

      # Ash applies policy checks as filters on reads (returns empty rather
      # than erroring); the user cannot see any variables when the feature
      # is off.
      assert {:ok, []} =
               Variable
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> Ash.read(tenant: tenant.id, actor: user)
    end

    test "Ash Variable create returns Forbidden", %{tenant: tenant, user: user} do
      assert {:error, %Ash.Error.Forbidden{}} =
               Variable
               |> Ash.Changeset.for_create(:create, %{
                 tenant_id: tenant.id,
                 key: "BLOCKED",
                 value: "v",
                 is_global: true
               })
               |> Ash.create(tenant: tenant.id, actor: user)
    end
  end

  describe "with :variables feature enabled" do
    setup do
      Licensing.put_test_override(:features, %{variables: true})
    end

    test "Variables tab is visible", %{conn: conn, user: user, tenant: tenant} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}")

      assert has_element?(view, "[phx-value-tab='variables']")
    end

    test "Ash Variable read returns variables for tenant member", %{
      tenant: tenant,
      user: user
    } do
      {:ok, _var} = create_variable(tenant, "TEST_KEY", "value")

      assert {:ok, [%Variable{key: "TEST_KEY"}]} =
               Variable
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> Ash.read(tenant: tenant.id, actor: user)
    end

    test "non-tenant-member cannot read variables even when feature is on", %{tenant: tenant} do
      # Verifies the feature gate's `authorize_if always()` does not bypass
      # the role-based read policy below it. Ash AND's all policies, so the
      # read policy's tenant-membership filter still applies and an outsider
      # sees zero rows.
      unique_id = System.unique_integer([:positive])

      outsider =
        create_user(%{
          email: "outsider-#{unique_id}@test.com",
          name: "Outsider #{unique_id}"
        })

      {:ok, _var} = create_variable(tenant, "SECRET_VAR", "should-not-be-visible")

      assert {:ok, []} =
               Variable
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> Ash.read(tenant: tenant.id, actor: outsider)
    end
  end

  # Each test in this block is responsible for setting :variables to the
  # required state via Licensing.put_test_override before calling Ash actions.
  # (The override is process-scoped and dies with the test process.)
  describe "MCP actions" do
    setup %{user: user} do
      # Build an actor that satisfies ApiKeyRole — the MCP policies look up
      # actor.__metadata__[:api_key].role to authorize.
      tenant_admin_actor = %{user | __metadata__: %{api_key: %{role: :tenant_admin}}}
      log_viewer_actor = %{user | __metadata__: %{api_key: %{role: :log_viewer}}}

      {:ok, tenant_admin_actor: tenant_admin_actor, log_viewer_actor: log_viewer_actor}
    end

    test "list_variables is forbidden when :variables feature is off", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      Licensing.put_test_override(:features, %{variables: false})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:list_variables, %{})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "get_variable is forbidden when :variables feature is off", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "TO_GET", "v")

      Licensing.put_test_override(:features, %{variables: false})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:get_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "create_variable is forbidden when :variables feature is off", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      Licensing.put_test_override(:features, %{variables: false})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:create_variable, %{
                 key: "BLOCKED",
                 value: "v"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "update_variable is forbidden when :variables feature is off", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "TO_UPDATE", "v")

      Licensing.put_test_override(:features, %{variables: false})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:update_variable, %{
                 variable_id: var.id,
                 value: "new"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "delete_variable stays allowed for tenant_admin when :variables feature is off (revert to free tier)",
         %{
           tenant: tenant,
           tenant_admin_actor: actor
         } do
      {:ok, var} = create_variable(tenant, "TO_DELETE", "v")

      Licensing.put_test_override(:features, %{variables: false})

      # Deleting a variable moves the tenant back toward the free-tier
      # default (no stored variables), so it must stay possible after a
      # licence lapse — see ReactiveProxy.Testing.Variable's policy block.
      assert {:ok, %{deleted: true}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:delete_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "list_variables succeeds when feature is on for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      Licensing.put_test_override(:features, %{variables: true})

      {:ok, _var} = create_variable(tenant, "VISIBLE", "v")

      assert {:ok, %{variables: [%{key: "VISIBLE"}], count: 1}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:list_variables, %{})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "create_variable forbidden for log_viewer even when feature is on", %{
      tenant: tenant,
      log_viewer_actor: actor
    } do
      Licensing.put_test_override(:features, %{variables: true})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:create_variable, %{
                 key: "WRITE_BLOCKED",
                 value: "v"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "update_variable forbidden for log_viewer even when feature is on", %{
      tenant: tenant,
      log_viewer_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "VIEWER_NO_UPDATE", "v")

      Licensing.put_test_override(:features, %{variables: true})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:update_variable, %{
                 variable_id: var.id,
                 value: "new"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "delete_variable forbidden for log_viewer even when feature is on", %{
      tenant: tenant,
      log_viewer_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "VIEWER_NO_DELETE", "v")

      Licensing.put_test_override(:features, %{variables: true})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:delete_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "get_variable succeeds when feature is on for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "GETTABLE", "v")

      Licensing.put_test_override(:features, %{variables: true})

      assert {:ok, %{key: "GETTABLE"}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:get_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "create_variable succeeds when feature is on for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      Licensing.put_test_override(:features, %{variables: true})

      assert {:ok, %{key: "NEW_VAR", value: "v"}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:create_variable, %{
                 key: "NEW_VAR",
                 value: "v",
                 is_global: true
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "update_variable succeeds when feature is on for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "BEFORE_UPDATE", "old")

      Licensing.put_test_override(:features, %{variables: true})

      assert {:ok, %{value: "new"}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:update_variable, %{
                 variable_id: var.id,
                 value: "new"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "delete_variable succeeds when feature is on for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "BEFORE_DELETE", "v")

      Licensing.put_test_override(:features, %{variables: true})

      assert {:ok, %{deleted: true}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:delete_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end
  end

  defp create_variable(tenant, key, value) do
    Variable
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      key: key,
      value: value,
      is_global: true
    })
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end
end
