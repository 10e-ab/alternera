defmodule AlterneraWeb.VariablesAccessTest do
  @moduledoc """
  Variables end-to-end: the tenant page's Variables entry, and who may read
  and write them through Ash and the MCP tools.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.Variable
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

  describe "variables" do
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

    test "non-tenant-member cannot read variables", %{tenant: tenant} do
      # The read policy's tenant-membership filter applies, so an outsider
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

  describe "MCP actions" do
    setup %{user: user} do
      # Build an actor that satisfies ApiKeyRole — the MCP policies look up
      # actor.__metadata__[:api_key].role to authorize.
      tenant_admin_actor = %{user | __metadata__: %{api_key: %{role: :tenant_admin}}}
      log_viewer_actor = %{user | __metadata__: %{api_key: %{role: :log_viewer}}}

      {:ok, tenant_admin_actor: tenant_admin_actor, log_viewer_actor: log_viewer_actor}
    end

    test "list_variables succeeds for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, _var} = create_variable(tenant, "VISIBLE", "v")

      assert {:ok, %{variables: [%{key: "VISIBLE"}], count: 1}} =
               Alternera.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:list_variables, %{})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "create_variable forbidden for log_viewer", %{
      tenant: tenant,
      log_viewer_actor: actor
    } do
      assert {:error, %Ash.Error.Forbidden{}} =
               Alternera.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:create_variable, %{
                 key: "WRITE_BLOCKED",
                 value: "v"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "update_variable forbidden for log_viewer", %{
      tenant: tenant,
      log_viewer_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "VIEWER_NO_UPDATE", "v")

      assert {:error, %Ash.Error.Forbidden{}} =
               Alternera.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:update_variable, %{
                 variable_id: var.id,
                 value: "new"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "delete_variable forbidden for log_viewer", %{
      tenant: tenant,
      log_viewer_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "VIEWER_NO_DELETE", "v")

      assert {:error, %Ash.Error.Forbidden{}} =
               Alternera.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:delete_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "get_variable succeeds for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "GETTABLE", "v")

      assert {:ok, %{key: "GETTABLE"}} =
               Alternera.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:get_variable, %{variable_id: var.id})
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "create_variable succeeds for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      assert {:ok, %{key: "NEW_VAR", value: "v"}} =
               Alternera.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:create_variable, %{
                 key: "NEW_VAR",
                 value: "v",
                 is_global: true
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "update_variable succeeds for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "BEFORE_UPDATE", "old")

      assert {:ok, %{value: "new"}} =
               Alternera.Mcp.AdminTools
               |> Ash.ActionInput.for_action(:update_variable, %{
                 variable_id: var.id,
                 value: "new"
               })
               |> Ash.run_action(actor: actor, tenant: tenant.id)
    end

    test "delete_variable succeeds for tenant_admin", %{
      tenant: tenant,
      tenant_admin_actor: actor
    } do
      {:ok, var} = create_variable(tenant, "BEFORE_DELETE", "v")

      assert {:ok, %{deleted: true}} =
               Alternera.Mcp.AdminTools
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
