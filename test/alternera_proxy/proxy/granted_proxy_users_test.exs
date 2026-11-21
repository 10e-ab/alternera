defmodule AlterneraProxy.Proxy.GrantedProxyUsersTest do
  @moduledoc """
  `GrantedProxyUsers`: a granted proxy user is read once and served from the
  cache; a refusal is not cached; a change to the user, or the tenant's
  disabled flag, drops the entry so the next call reads again.

  async: false — the cache is one named ETS table.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.{Authenticator, GrantedProxyUsers}

  @table :proxy_granted_users_cache

  setup do
    GrantedProxyUsers.init_cache()
    tenant = create_tenant()
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    on_exit(fn -> GrantedProxyUsers.forget(user.id) end)
    %{tenant: tenant, user: user}
  end

  defp cached?(tenant, user), do: :ets.lookup(@table, {tenant.id, user.id}) != []

  test "a granted user is cached, and served from the cache", %{tenant: tenant, user: user} do
    assert {:ok, %{id: id}} = GrantedProxyUsers.fetch(tenant.id, user.id)
    assert id == user.id
    assert cached?(tenant, user)

    # The cached entry answers even when the database no longer would: only
    # the invalidation below, which every write runs, takes it away.
    :ets.update_element(@table, {tenant.id, user.id}, {2, %{user | display_name: "cached"}})
    assert {:ok, %{display_name: "cached"}} = GrantedProxyUsers.fetch(tenant.id, user.id)
  end

  test "a refusal is not cached", %{tenant: tenant} do
    ungranted = create_proxy_user(tenant, %{pipelines_may_act_as: false})

    assert {:error, :not_found} = GrantedProxyUsers.fetch(tenant.id, ungranted.id)
    refute cached?(tenant, ungranted)
    assert {:error, :not_found} = GrantedProxyUsers.fetch(tenant.id, nil)
  end

  test "updating the user drops its entry", %{tenant: tenant, user: user} do
    assert {:ok, _} = GrantedProxyUsers.fetch(tenant.id, user.id)

    user
    |> Ash.Changeset.for_update(:update, %{pipelines_may_act_as: false})
    |> Ash.update!(authorize?: false)

    refute cached?(tenant, user)
    assert {:error, :not_found} = GrantedProxyUsers.fetch(tenant.id, user.id)
  end

  # A revocation that commits while the grant is being read: its drop finds
  # nothing to drop, and the user read before it must not be cached.
  test "a grant read while it is revoked is not cached", %{tenant: tenant, user: user} do
    handler = {__MODULE__, make_ref()}
    reader = self()

    :telemetry.attach(
      handler,
      [:alternera_proxy, :repo, :query],
      fn _event, _measurements, %{source: source}, _config ->
        if self() == reader and source == "proxy_users",
          do: GrantedProxyUsers.forget(user.id)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, _} = GrantedProxyUsers.fetch(tenant.id, user.id)
    :telemetry.detach(handler)

    refute cached?(tenant, user)
  end

  test "a tenant invalidation drops the tenant's entries only", %{tenant: tenant, user: user} do
    other_tenant = create_tenant()
    other = create_proxy_user(other_tenant, %{pipelines_may_act_as: true})
    on_exit(fn -> GrantedProxyUsers.forget(other.id) end)

    assert {:ok, _} = GrantedProxyUsers.fetch(tenant.id, user.id)
    assert {:ok, _} = GrantedProxyUsers.fetch(other_tenant.id, other.id)

    Authenticator.invalidate_tenant_cache(tenant.id)

    refute cached?(tenant, user)
    assert cached?(other_tenant, other)
  end
end
