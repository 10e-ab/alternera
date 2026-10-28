defmodule AlterneraProxy.Proxy.ReverseSiteConnectionCapTest do
  @moduledoc """
  `max_concurrent_connections` on a reverse site (REV-5 of
  `docs/PROXY_SECURITY_REVIEW.md`): empty means no cap of the site's own, a
  positive value is stored, zero and negative values are refused, and an
  update can clear it again.
  """
  # async: false — `put_reverse_proxy_feature/1` rewrites the global
  # :alternera_proxy, :features app env.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.ReverseProxyTestHelpers

  setup do
    ReverseProxyTestHelpers.put_reverse_proxy_feature(true)
    {:ok, tenant: ReverseProxyTestHelpers.create_reverse_tenant!()}
  end

  defp create_site(tenant, extra \\ %{}) do
    ReverseSite
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          name: "site-#{System.unique_integer([:positive])}",
          hostnames: [ReverseProxyTestHelpers.unique_hostname("cap")],
          upstream_scheme: :http,
          upstream_host: "origin.example",
          upstream_port: 8080
        },
        extra
      ),
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.create()
  end

  defp update_site(site, attrs) do
    site
    |> Ash.Changeset.for_update(:update, attrs, tenant: site.tenant_id, authorize?: false)
    |> Ash.update()
  end

  test "defaults to nil, meaning no cap of its own", %{tenant: tenant} do
    assert {:ok, site} = create_site(tenant)
    assert site.max_concurrent_connections == nil
  end

  test "refuses zero and a negative value on create and update", %{tenant: tenant} do
    assert {:error, _} = create_site(tenant, %{max_concurrent_connections: 0})
    assert {:error, _} = create_site(tenant, %{max_concurrent_connections: -1})

    assert {:ok, site} = create_site(tenant)
    assert {:error, error} = update_site(site, %{max_concurrent_connections: 0})
    assert Enum.any?(error.errors, &(Map.get(&1, :field) == :max_concurrent_connections))
    assert {:error, _} = update_site(site, %{max_concurrent_connections: -1})
  end

  test "a positive value is stored and can be updated", %{tenant: tenant} do
    assert {:ok, site} = create_site(tenant, %{max_concurrent_connections: 5})
    assert site.max_concurrent_connections == 5

    assert {:ok, updated} = update_site(site, %{max_concurrent_connections: 12})
    assert updated.max_concurrent_connections == 12

    reloaded = Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)
    assert reloaded.max_concurrent_connections == 12
  end

  test "an update can clear it back to nil", %{tenant: tenant} do
    assert {:ok, site} = create_site(tenant, %{max_concurrent_connections: 5})
    assert {:ok, cleared} = update_site(site, %{max_concurrent_connections: nil})
    assert cleared.max_concurrent_connections == nil

    reloaded = Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)
    assert reloaded.max_concurrent_connections == nil
  end

  test "an update that leaves it out keeps it", %{tenant: tenant} do
    assert {:ok, site} = create_site(tenant, %{max_concurrent_connections: 5})
    assert {:ok, updated} = update_site(site, %{name: "renamed"})
    assert updated.max_concurrent_connections == 5
  end
end
