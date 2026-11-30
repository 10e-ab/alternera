defmodule AlterneraProxyWeb.JsonApi.SuperAdminKeyRoleTest do
  @moduledoc """
  A super admin's API key acts with the key's role, not the user's: the
  licensed super-admin bypass must not lift a `log_viewer` key past the role
  floor on the JSON:API.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.TestHelpers

  setup do
    AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{is_super_admin: true})
    %{tenant: tenant, admin: admin}
  end

  defp key(admin, tenant, role) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin.id,
          tenant_id: tenant.id,
          name: "super-admin-key-#{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key]
  end

  defp create_test(conn, key, tenant) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/vnd.api+json")
    |> post(
      "/api/tenants/#{tenant.id}/tests",
      Jason.encode!(%{
        "data" => %{
          "type" => "test",
          "attributes" => %{
            "tenant_id" => tenant.id,
            "name" => "Key role #{System.unique_integer([:positive])}",
            "type" => "mock",
            "status_code" => 200
          }
        }
      })
    )
  end

  test "a super admin's log_viewer key cannot write", ctx do
    conn = create_test(ctx.conn, key(ctx.admin, ctx.tenant, :log_viewer), ctx.tenant)
    assert conn.status == 403
  end

  test "a super admin's super_admin key still writes", ctx do
    conn = create_test(ctx.conn, key(ctx.admin, ctx.tenant, :super_admin), ctx.tenant)
    assert conn.status == 201
  end

  test "a lower key gets no bypass: without a membership it cannot write", ctx do
    conn = create_test(ctx.conn, key(ctx.admin, ctx.tenant, :test_admin), ctx.tenant)
    assert conn.status == 403
  end

  test "a lower key writes what its role may where its user is a member", ctx do
    TestHelpers.create_membership(ctx.admin, ctx.tenant, "tenant_admin")
    conn = create_test(ctx.conn, key(ctx.admin, ctx.tenant, :test_admin), ctx.tenant)
    assert conn.status == 201
  end

  test "a log_viewer key stays read-only even where its user is a tenant admin", ctx do
    TestHelpers.create_membership(ctx.admin, ctx.tenant, "tenant_admin")
    conn = create_test(ctx.conn, key(ctx.admin, ctx.tenant, :log_viewer), ctx.tenant)
    assert conn.status == 403
  end

  # The assistant's own key: a super admin works in tenants they are not a
  # member of, and `ConversationKey` mints them a tenant_admin key there.
  describe "SuperAdminCheck and a conversation key" do
    alias AlterneraProxy.Policies.SuperAdminCheck

    defp with_key(admin, key),
      do: %{admin | __metadata__: Map.put(admin.__metadata__ || %{}, :api_key, key)}

    test "a tenant_admin conversation key keeps the bypass", %{admin: admin} do
      key = %{role: :tenant_admin, conversation_id: Ecto.UUID.generate()}
      assert SuperAdminCheck.match?(with_key(admin, key), %{}, [])
    end

    test "a lower conversation key, and a person's tenant_admin key, do not", %{admin: admin} do
      lower = %{role: :log_viewer, conversation_id: Ecto.UUID.generate()}
      persons = %{role: :tenant_admin, conversation_id: nil}

      refute SuperAdminCheck.match?(with_key(admin, lower), %{}, [])
      refute SuperAdminCheck.match?(with_key(admin, persons), %{}, [])
    end
  end
end
