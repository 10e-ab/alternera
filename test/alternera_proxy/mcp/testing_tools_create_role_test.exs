defmodule AlterneraProxy.Mcp.TestingToolsCreateRoleTest do
  @moduledoc """
  Role matrix for the MCP `create_test` and `create_test_from_exchange`
  tools. `TestingTools`' own generic-action policy already gates both on
  `ApiKeyRole roles: [:tenant_admin, :test_admin]`
  (`AlterneraProxy.Checks.ApiKeyRole`); this pins that the underlying
  `AlterneraProxy.Testing.Test` resource's own create policy — now requiring
  `tenant_admin`/`test_admin` via `ActorTenantMembership` — does not add a
  second, conflicting bar for the same two roles, and that a log_viewer is
  still refused (belt and suspenders: refused at the tool layer already).
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.Testing.Test

  setup do
    %{tenant: create_tenant()}
  end

  defp run(action, args, actor, tenant) do
    TestingTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp create_exchange!(tenant) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/1",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp forbidden?({:error, %Ash.Error.Forbidden{}}), do: true
  defp forbidden?(_), do: false

  describe "create_test" do
    test "log_viewer is refused", %{tenant: tenant} do
      actor = member_with_key(tenant, :log_viewer)

      assert forbidden?(
               run(
                 :create_test,
                 %{name: "role matrix mock", type: "mock", status_code: 200},
                 actor,
                 tenant
               )
             )
    end

    test "test_admin can create", %{tenant: tenant} do
      actor = member_with_key(tenant, :test_admin)

      assert {:ok, %{id: _}} =
               run(
                 :create_test,
                 %{name: "role matrix mock", type: "mock", status_code: 200},
                 actor,
                 tenant
               )
    end

    test "tenant_admin can create", %{tenant: tenant} do
      actor = member_with_key(tenant, :tenant_admin)

      assert {:ok, %{id: _}} =
               run(
                 :create_test,
                 %{name: "role matrix mock", type: "mock", status_code: 200},
                 actor,
                 tenant
               )
    end

    test "a key whose role is lower than its owner's membership is refused", %{tenant: tenant} do
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      actor = with_api_key(user, :log_viewer)

      assert forbidden?(
               run(
                 :create_test,
                 %{name: "role matrix mock", type: "mock", status_code: 200},
                 actor,
                 tenant
               )
             )
    end
  end

  describe "create_test_from_exchange" do
    test "log_viewer is refused", %{tenant: tenant} do
      exchange = create_exchange!(tenant)
      actor = member_with_key(tenant, :log_viewer)

      assert forbidden?(
               run(
                 :create_test_from_exchange,
                 %{exchange_id: exchange.id, type: "mock"},
                 actor,
                 tenant
               )
             )
    end

    test "test_admin can create", %{tenant: tenant} do
      exchange = create_exchange!(tenant)
      actor = member_with_key(tenant, :test_admin)

      assert {:ok, %{id: _}} =
               run(
                 :create_test_from_exchange,
                 %{exchange_id: exchange.id, type: "mock"},
                 actor,
                 tenant
               )
    end

    test "tenant_admin can create", %{tenant: tenant} do
      exchange = create_exchange!(tenant)
      actor = member_with_key(tenant, :tenant_admin)

      assert {:ok, %{id: _}} =
               run(
                 :create_test_from_exchange,
                 %{exchange_id: exchange.id, type: "mock"},
                 actor,
                 tenant
               )
    end
  end

  describe "non-human creators keep working" do
    test "the system actor bypasses both layers", %{tenant: tenant} do
      actor = AlterneraProxy.SystemActor.new()

      assert {:ok, %Test{}} =
               Test
               |> Ash.Changeset.for_create(
                 :create,
                 %{tenant_id: tenant.id, name: "system mock", type: :mock, status_code: 200},
                 actor: actor,
                 tenant: tenant.id
               )
               |> Ash.create(actor: actor, tenant: tenant.id)
    end
  end
end
