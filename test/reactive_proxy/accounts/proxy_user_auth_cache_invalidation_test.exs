defmodule ReactiveProxy.Accounts.ProxyUserAuthCacheInvalidationTest do
  @moduledoc """
  `Authenticator` caches auth decisions for `auth_cache_ttl_ms` (5 minutes by
  default). Only one of seven mutation paths used to invalidate that cache — the
  spy/rule version update in the proxy users tab — so disabling a proxy user,
  deleting one, or regenerating its password left the old decision live for up
  to five minutes. Those are exactly the operations someone reaches for when
  access has to stop immediately.

  Invalidation now hangs off the resources, so these tests go through Ash rather
  than the UI: that is the whole point of the fix — every caller (LiveView, MCP,
  JSON:API, seeds) gets it, not just the one that remembered.
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers, only: [create_tenant: 1, create_proxy_user: 2]

  alias ReactiveProxy.Accounts.ProxyIpAddress
  alias ReactiveProxy.Proxy.Authenticator

  setup do
    # Isolated ETS tables for this test process; the after_transaction hook runs
    # in the caller, so it sees the same process-dictionary table names.
    :ok = Authenticator.start_test_instance(self())

    tenant = create_tenant(%{})
    proxy_user = create_proxy_user(tenant, %{})

    %{tenant: tenant, proxy_user: proxy_user}
  end

  # The exact shape Authenticator writes for a basic-auth hit (authenticator.ex
  # :394) — {proxy_user_id, tenant_id, display_name, mock_version, spy_version,
  # rule_version}. Seeding a shorter tuple would still be cleared by the match
  # spec, so these tests would pass even if the 6-tuple clause were dropped from
  # invalidate_proxy_user_cache/1 — the very regression that would silently
  # restore the five-minute revocation lag.
  defp seed_auth_cache(proxy_user_id) do
    :ets.insert(
      Authenticator.auth_table_name(),
      {"cache-key-#{proxy_user_id}", {proxy_user_id, "tenant", "name", 1, 1, 1}, far_future()}
    )
  end

  defp seed_ip_cache(proxy_user_id) do
    :ets.insert(
      Authenticator.ip_table_name(),
      {"1.2.3.4", proxy_user_id, :a, :b, :c, :d, :e, :f, :g}
    )
  end

  defp far_future, do: System.monotonic_time(:millisecond) + 600_000

  defp auth_cached?(proxy_user_id) do
    Authenticator.auth_table_name()
    |> :ets.tab2list()
    |> Enum.any?(fn
      {_key, value, _expiry} when is_tuple(value) -> elem(value, 0) == proxy_user_id
      _ -> false
    end)
  end

  defp ip_cached?(proxy_user_id) do
    Authenticator.ip_table_name()
    |> :ets.tab2list()
    |> Enum.any?(&(is_tuple(&1) and tuple_size(&1) == 9 and elem(&1, 1) == proxy_user_id))
  end

  describe "ProxyUser mutations" do
    test "disabling a proxy user drops its cached auth", ctx do
      seed_auth_cache(ctx.proxy_user.id)
      assert auth_cached?(ctx.proxy_user.id)

      {:ok, _} =
        ctx.proxy_user
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute auth_cached?(ctx.proxy_user.id)
    end

    test "regenerating the password drops its cached auth", ctx do
      # Otherwise the old password keeps working for the rest of the TTL.
      seed_auth_cache(ctx.proxy_user.id)

      {:ok, _} =
        ctx.proxy_user
        |> Ash.Changeset.for_update(:regenerate, %{})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute auth_cached?(ctx.proxy_user.id)
    end

    test "deleting a proxy user drops its cached auth", ctx do
      # The sharpest case: without this a deleted user authenticates for 5 more
      # minutes. Destroy returns :ok, so the id comes from the changeset data.
      seed_auth_cache(ctx.proxy_user.id)

      :ok = Ash.destroy(ctx.proxy_user, authorize?: false, tenant: ctx.tenant.id)

      refute auth_cached?(ctx.proxy_user.id)
    end

    test "a real cached credential stops working the moment the user is disabled", ctx do
      # End-to-end rather than seeded: proves invalidation clears what the
      # authenticator actually writes, not just what this test invents.
      proxy_user = create_proxy_user(ctx.tenant, %{auth_mode: :basic})
      password = proxy_user.__metadata__[:plaintext_password]

      headers = %{
        "proxy-authorization" => "Basic #{Base.encode64("#{proxy_user.username}:#{password}")}"
      }

      assert {:ok, _, _} = Authenticator.authenticate(headers)
      assert auth_cached?(proxy_user.id)

      {:ok, _} =
        proxy_user
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "an unrelated proxy user's cache is left alone", ctx do
      other = create_proxy_user(ctx.tenant, %{})
      seed_auth_cache(ctx.proxy_user.id)
      seed_auth_cache(other.id)

      {:ok, _} =
        ctx.proxy_user
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute auth_cached?(ctx.proxy_user.id)
      assert auth_cached?(other.id), "invalidation must be scoped to the changed user"
    end
  end

  describe "ProxyIpAddress mutations" do
    setup ctx do
      {:ok, ip} =
        ProxyIpAddress
        |> Ash.Changeset.for_create(:create, %{
          proxy_user_id: ctx.proxy_user.id,
          tenant_id: ctx.tenant.id,
          ip_address: "203.0.113.10",
          active: true
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      %{ip: ip}
    end

    test "adding an allowlist entry drops the cached IP decision", ctx do
      # :create matters as much as the others — the cache can hold a
      # "not authorized" decision for the address being added right now.
      seed_ip_cache(ctx.proxy_user.id)

      {:ok, _} =
        ProxyIpAddress
        |> Ash.Changeset.for_create(:create, %{
          proxy_user_id: ctx.proxy_user.id,
          tenant_id: ctx.tenant.id,
          ip_address: "203.0.113.11",
          active: true
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      refute ip_cached?(ctx.proxy_user.id)
    end

    test "deactivating an allowlist entry drops the cached IP decision", ctx do
      seed_ip_cache(ctx.proxy_user.id)

      {:ok, _} =
        ctx.ip
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute ip_cached?(ctx.proxy_user.id)
    end

    test "deleting an allowlist entry drops the cached IP decision", ctx do
      seed_ip_cache(ctx.proxy_user.id)

      :ok = Ash.destroy(ctx.ip, authorize?: false, tenant: ctx.tenant.id)

      refute ip_cached?(ctx.proxy_user.id)
    end
  end
end
