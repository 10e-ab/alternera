defmodule AlterneraProxy.Testing.TestCreatePolicyTest do
  @moduledoc """
  Authorization tests for `AlterneraProxy.Testing.Test`'s `:create` and
  `:create_from_exchange` policies.

  Before this fix, `:create` was `authorize_if actor_present()` — any
  authenticated actor, including a bare `log_viewer`, could create a mock or
  spy. Creating a test now requires `tenant_admin` or `test_admin`, the same
  floor `AlterneraProxy.Pipelines.Pipeline`'s create policy already
  enforces, via the same `AlterneraProxy.Checks.ActorTenantMembership` +
  `AlterneraProxy.Checks.ApiKeyInsufficientRole` pair.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test

  setup do
    %{tenant: create_tenant()}
  end

  # A member of `tenant` in `role`, as a session (non-API-key) actor.
  defp member(tenant, role) do
    user = create_user()
    create_membership(user, tenant, role)
    user
  end

  # A `test_admin` member whose membership has since been disabled.
  defp disabled_member(tenant) do
    user = create_user()
    membership = create_membership(user, tenant, "test_admin")

    {:ok, _} =
      membership
      |> Ash.Changeset.for_update(:update, %{disabled: true})
      |> Ash.update(authorize?: false, tenant: tenant.id)

    user
  end

  defp super_admin, do: create_user(%{is_super_admin: true})

  # config/test.exs defaults `pro: true, pro_edition: true`, so
  # `super_admin_bypass` is ON by default in this suite.
  defp disable_super_admin_bypass! do
    AlterneraProxy.Licensing.put_test_override(:pro, false)
    AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: false})
  end

  defp create_attrs(tenant, overrides) do
    Map.merge(
      %{
        tenant_id: tenant.id,
        name: "Policy Test Mock #{System.unique_integer([:positive])}",
        type: :mock,
        status_code: 200
      },
      overrides
    )
  end

  defp create_as(tenant, actor, overrides \\ %{}) do
    Test
    |> Ash.Changeset.for_create(:create, create_attrs(tenant, overrides),
      tenant: tenant.id,
      actor: actor
    )
    |> Ash.create(tenant: tenant.id, actor: actor)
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

  defp create_from_exchange_as(tenant, exchange, actor) do
    Test
    |> Ash.Changeset.for_create(
      :create_from_exchange,
      %{exchange_id: exchange.id, type: :mock},
      tenant: tenant.id,
      actor: actor
    )
    |> Ash.create(tenant: tenant.id, actor: actor)
  end

  defp forbidden?({:error, %Ash.Error.Forbidden{}}), do: true
  defp forbidden?(_), do: false

  describe "create policy" do
    test "log_viewer is refused", %{tenant: tenant} do
      assert forbidden?(create_as(tenant, member(tenant, "log_viewer")))
    end

    test "test_admin is allowed", %{tenant: tenant} do
      assert {:ok, %Test{}} = create_as(tenant, member(tenant, "test_admin"))
    end

    test "tenant_admin is allowed", %{tenant: tenant} do
      assert {:ok, %Test{}} = create_as(tenant, member(tenant, "tenant_admin"))
    end

    test "a member with no membership at all is refused", %{tenant: tenant} do
      assert forbidden?(create_as(tenant, create_user()))
    end

    test "a disabled test_admin membership is refused", %{tenant: tenant} do
      assert forbidden?(create_as(tenant, disabled_member(tenant)))
    end

    test "a membership in a different tenant is refused", %{tenant: tenant} do
      other_tenant = create_tenant()
      user = member(other_tenant, "tenant_admin")

      assert forbidden?(create_as(tenant, user))
    end

    test "a licensed super admin is allowed even with no membership", %{tenant: tenant} do
      AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})

      assert {:ok, %Test{}} = create_as(tenant, super_admin())
    end

    test "an unlicensed super admin with no membership is refused", %{tenant: tenant} do
      disable_super_admin_bypass!()

      assert forbidden?(create_as(tenant, super_admin()))
    end
  end

  describe "create_from_exchange policy" do
    test "log_viewer is refused", %{tenant: tenant} do
      exchange = create_exchange!(tenant)
      assert forbidden?(create_from_exchange_as(tenant, exchange, member(tenant, "log_viewer")))
    end

    test "test_admin is allowed", %{tenant: tenant} do
      exchange = create_exchange!(tenant)

      assert {:ok, %Test{}} =
               create_from_exchange_as(tenant, exchange, member(tenant, "test_admin"))
    end

    test "tenant_admin is allowed", %{tenant: tenant} do
      exchange = create_exchange!(tenant)

      assert {:ok, %Test{}} =
               create_from_exchange_as(tenant, exchange, member(tenant, "tenant_admin"))
    end

    test "a disabled test_admin membership is refused", %{tenant: tenant} do
      exchange = create_exchange!(tenant)
      assert forbidden?(create_from_exchange_as(tenant, exchange, disabled_member(tenant)))
    end
  end

  describe "API key actor behaviour" do
    test "a tenant_admin API key can create", %{tenant: tenant} do
      creator = member_with_key(tenant, :tenant_admin)
      assert {:ok, %Test{}} = create_as(tenant, creator)
    end

    test "a test_admin API key can create", %{tenant: tenant} do
      creator = member_with_key(tenant, :test_admin)
      assert {:ok, %Test{}} = create_as(tenant, creator)
    end

    test "a log_viewer API key is refused", %{tenant: tenant} do
      assert forbidden?(create_as(tenant, member_with_key(tenant, :log_viewer)))
    end

    test "a key whose role is lower than its owner's membership is refused", %{tenant: tenant} do
      # Owner is tenant_admin, but the key itself only claims log_viewer —
      # ApiKeyInsufficientRole judges the key's own (capped) effective role.
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      creator = with_api_key(user, :log_viewer)

      assert forbidden?(create_as(tenant, creator))
    end

    test "a key whose role exceeds its owner's current membership is refused", %{tenant: tenant} do
      user = create_user()
      membership = create_membership(user, tenant, "test_admin")
      creator = with_api_key(user, :test_admin)

      # Owner is demoted to log_viewer after the key was minted.
      membership
      |> Ash.Changeset.for_update(:update, %{role: :log_viewer})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      assert forbidden?(create_as(tenant, creator))
    end
  end
end
