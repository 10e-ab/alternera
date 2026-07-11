defmodule ReactiveProxyWeb.VariablesFeatureGateTest do
  @moduledoc """
  Verifies the :variables licensing feature gates UI navigation, tab content,
  and Ash policy authorization end-to-end.

  Runs synchronously because it mutates the global :features application env.
  """

  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Variable
  require Ash.Query

  setup do
    original_features = Application.get_env(:reactive_proxy, :features)

    on_exit(fn ->
      if is_nil(original_features),
        do: Application.delete_env(:reactive_proxy, :features),
        else: Application.put_env(:reactive_proxy, :features, original_features)
    end)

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
      Application.put_env(:reactive_proxy, :features, %{variables: false})
      :ok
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

    test "Variables tab content is hidden even when navigated directly", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, _var} = create_variable(tenant, "BASE_URL", "https://api.example.com")

      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

      refute has_element?(view, "*", "BASE_URL")
      # Direct URL navigation to the disabled tab shows a clear empty state
      # rather than a blank content area
      assert has_element?(view, "p", "Variables are not available on your current plan.")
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
      Application.put_env(:reactive_proxy, :features, %{variables: true})
      :ok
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
  # required state via Application.put_env before calling Ash actions.
  # (The outer setup's on_exit restores the original env after every test.)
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
      Application.put_env(:reactive_proxy, :features, %{variables: false})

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

      Application.put_env(:reactive_proxy, :features, %{variables: false})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:get_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "create_variable is forbidden when :variables feature is off", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      Application.put_env(:reactive_proxy, :features, %{variables: false})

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

      Application.put_env(:reactive_proxy, :features, %{variables: false})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:update_variable, %{
                 variable_id: var.id,
                 value: "new"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "delete_variable is forbidden when :variables feature is off", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "TO_DELETE", "v")

      Application.put_env(:reactive_proxy, :features, %{variables: false})

      assert {:error, %Ash.Error.Forbidden{}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:delete_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "list_variables succeeds when feature is on for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      Application.put_env(:reactive_proxy, :features, %{variables: true})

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
      Application.put_env(:reactive_proxy, :features, %{variables: true})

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

      Application.put_env(:reactive_proxy, :features, %{variables: true})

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

      Application.put_env(:reactive_proxy, :features, %{variables: true})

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

      Application.put_env(:reactive_proxy, :features, %{variables: true})

      assert {:ok, %{key: "GETTABLE"}} =
               ReactiveProxy.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:get_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "create_variable succeeds when feature is on for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      Application.put_env(:reactive_proxy, :features, %{variables: true})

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

      Application.put_env(:reactive_proxy, :features, %{variables: true})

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

      Application.put_env(:reactive_proxy, :features, %{variables: true})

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
