defmodule Alternera.Accounts.ClientAuthCacheInvalidationTest do
  @moduledoc """
  `Authenticator` caches auth decisions for `auth_cache_ttl_ms` (5 minutes by
  default). Only one of seven mutation paths used to invalidate that cache — the
  spy/pipeline version update in the clients tab — so disabling a client,
  deleting one, or regenerating its password left the old decision live for up
  to five minutes. Those are exactly the operations someone reaches for when
  access has to stop immediately.

  Invalidation now hangs off the resources, so these tests go through Ash rather
  than the UI: that is the whole point of the fix — every caller (LiveView, MCP,
  JSON:API, seeds) gets it, not just the one that remembered.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_tenant: 1, create_client: 2]

  alias Alternera.Accounts.ProxyIpAddress
  alias Alternera.Proxy.Authenticator

  setup do
    # Isolated ETS tables for this test process; the after_transaction hook runs
    # in the caller, so it sees the same process-dictionary table names.
    :ok = Authenticator.start_test_instance(self())

    tenant = create_tenant(%{})

    # :ip among the methods — the IP-cache load excludes users without it
    # (unified auth model), and these tests exercise IP-cache invalidation.
    client = create_client(tenant, %{auth_methods: [:password, :ip], auth_match: :any})

    %{tenant: tenant, client: client}
  end

  # The exact shape Authenticator writes for a basic-auth hit —
  # {client_id, tenant_id, display_name, mock_version, spy_version,
  # auth_methods, auth_match, password mark}. Seeding a shorter tuple would
  # still be cleared by the match spec, so these tests would pass even if
  # the 8-tuple clause were dropped from invalidate_client_cache/1 —
  # the very regression that would silently restore the five-minute
  # revocation lag.
  defp seed_auth_cache(client_id) do
    :ets.insert(
      Authenticator.auth_table_name(),
      {"cache-key-#{client_id}", {client_id, "tenant", "name", 1, 1, [:password], :any, "mark"},
       far_future()}
    )
  end

  defp seed_ip_cache(client_id) do
    :ets.insert(
      Authenticator.ip_table_name(),
      {"1.2.3.4", client_id, :a, :b, :c, :d, :e, :f}
    )
  end

  defp far_future, do: System.monotonic_time(:millisecond) + 600_000

  defp auth_cached?(client_id) do
    Authenticator.auth_table_name()
    |> :ets.tab2list()
    |> Enum.any?(fn
      {_key, value, _expiry} when is_tuple(value) -> elem(value, 0) == client_id
      _ -> false
    end)
  end

  defp ip_cached?(client_id) do
    Authenticator.ip_table_name()
    |> :ets.tab2list()
    |> Enum.any?(&(is_tuple(&1) and tuple_size(&1) == 8 and elem(&1, 1) == client_id))
  end

  # The fake entry planted by seed_ip_cache/1 — distinguishable from entries
  # the targeted post-invalidation reload re-resolves from the DB.
  defp stale_seed_cached? do
    :ets.lookup(Authenticator.ip_table_name(), "1.2.3.4") != []
  end

  describe "Client mutations" do
    test "disabling a client drops its cached auth", ctx do
      seed_auth_cache(ctx.client.id)
      assert auth_cached?(ctx.client.id)

      {:ok, _} =
        ctx.client
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute auth_cached?(ctx.client.id)
    end

    test "regenerating the password drops its cached auth", ctx do
      # Otherwise the old password keeps working for the rest of the TTL.
      seed_auth_cache(ctx.client.id)

      {:ok, _} =
        ctx.client
        |> Ash.Changeset.for_update(:regenerate, %{})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute auth_cached?(ctx.client.id)
    end

    test "deleting a client drops its cached auth", ctx do
      # The sharpest case: without this a deleted user authenticates for 5 more
      # minutes. Destroy returns :ok, so the id comes from the changeset data.
      seed_auth_cache(ctx.client.id)

      :ok = Ash.destroy(ctx.client, authorize?: false, tenant: ctx.tenant.id)

      refute auth_cached?(ctx.client.id)
    end

    test "a real cached credential stops working the moment the user is disabled", ctx do
      # End-to-end rather than seeded: proves invalidation clears what the
      # authenticator actually writes, not just what this test invents.
      client = create_client(ctx.tenant, %{auth_methods: [:password], auth_match: :any})
      password = client.__metadata__[:plaintext_password]

      headers = %{
        "proxy-authorization" => "Basic #{Base.encode64("#{client.username}:#{password}")}"
      }

      assert {:ok, _, _} = Authenticator.authenticate(headers)
      assert auth_cached?(client.id)

      {:ok, _} =
        client
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      assert {:error, :authentication_failed} = Authenticator.authenticate(headers)
    end

    test "an unrelated client's cache is left alone", ctx do
      other = create_client(ctx.tenant, %{})
      seed_auth_cache(ctx.client.id)
      seed_auth_cache(other.id)

      {:ok, _} =
        ctx.client
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute auth_cached?(ctx.client.id)
      assert auth_cached?(other.id), "invalidation must be scoped to the changed user"
    end
  end

  describe "ProxyIpAddress mutations" do
    setup ctx do
      {:ok, ip} =
        ProxyIpAddress
        |> Ash.Changeset.for_create(:create, %{
          client_id: ctx.client.id,
          tenant_id: ctx.tenant.id,
          ip_address: "203.0.113.10",
          active: true
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      %{ip: ip}
    end

    test "adding an allowlist entry replaces the stale IP decision with the fresh one", ctx do
      # :create matters as much as the others — the cache can hold a
      # "not authorized" decision for the address being added right now.
      # Invalidation re-resolves the user's entries from the DB, so the
      # stale seeded entry must be gone and the just-added IP present.
      seed_ip_cache(ctx.client.id)

      {:ok, _} =
        ProxyIpAddress
        |> Ash.Changeset.for_create(:create, %{
          client_id: ctx.client.id,
          tenant_id: ctx.tenant.id,
          ip_address: "203.0.113.11",
          active: true
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      refute stale_seed_cached?()

      assert [{_, _, _, _, _, _, _, _}] =
               :ets.lookup(Authenticator.ip_table_name(), "203.0.113.11")
    end

    test "deactivating an allowlist entry drops the cached IP decision", ctx do
      seed_ip_cache(ctx.client.id)

      {:ok, _} =
        ctx.ip
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute ip_cached?(ctx.client.id)
    end

    test "deleting an allowlist entry drops the cached IP decision", ctx do
      seed_ip_cache(ctx.client.id)

      :ok = Ash.destroy(ctx.ip, authorize?: false, tenant: ctx.tenant.id)

      refute ip_cached?(ctx.client.id)
    end
  end

  describe "targeted reload on invalidation" do
    # See the comment in Authenticator.invalidate_client_cache/1: delete
    # alone locks the user's IPs out until the TTL expires; deleting the
    # :last_refresh marker instead causes a false cold start (full-table
    # reload + AuthRateLimiter.clear for every IP). The contract is therefore:
    # re-resolve this user's entries, touch nothing global.

    test "invalidation re-resolves the user's active allowlisted IPs", ctx do
      {:ok, _} =
        ProxyIpAddress
        |> Ash.Changeset.for_create(:create, %{
          client_id: ctx.client.id,
          tenant_id: ctx.tenant.id,
          ip_address: "203.0.113.42",
          active: true
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      # Wipe the cache to simulate the entries having been consumed/stale,
      # then invalidate directly: the entry must come back without any full
      # refresh (no :last_refresh manipulation involved).
      :ets.match_delete(
        Authenticator.ip_table_name(),
        {:_, ctx.client.id, :_, :_, :_, :_, :_, :_}
      )

      refute ip_cached?(ctx.client.id)

      Authenticator.invalidate_client_cache(ctx.client.id)

      assert [{_, _, _, _, _, _, _, _}] =
               :ets.lookup(Authenticator.ip_table_name(), "203.0.113.42")
    end

    test "invalidation leaves the :last_refresh marker untouched", ctx do
      marker = System.monotonic_time(:millisecond)
      :ets.insert(Authenticator.ip_table_name(), {:last_refresh, marker})

      Authenticator.invalidate_client_cache(ctx.client.id)

      assert :ets.lookup(Authenticator.ip_table_name(), :last_refresh) ==
               [{:last_refresh, marker}]
    end

    test "a disabled user's entries are not re-resolved", ctx do
      seed_ip_cache(ctx.client.id)

      {:ok, _} =
        ctx.client
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute ip_cached?(ctx.client.id)
    end
  end

  # What a node the write hooks did not reach sees: the row changed, its
  # cache not dropped.
  describe "a change made on another node" do
    defp basic(client, password),
      do: %{"proxy-authorization" => "Basic " <> Base.encode64("#{client.username}:#{password}")}

    defp elsewhere!(client, set) do
      import Ecto.Query

      {1, _} =
        from(c in Alternera.Accounts.Client, where: c.id == ^client.id)
        |> Alternera.Repo.update_all(set: set)
    end

    setup %{tenant: tenant} do
      client = create_client(tenant, %{auth_methods: [:password], auth_match: :any})
      headers = basic(client, client.__metadata__[:plaintext_password])
      assert {:ok, _, _} = Authenticator.authenticate(headers, "203.0.113.9")
      # Without the entry, a refusal below would say nothing about the re-check.
      assert auth_cached?(client.id)
      %{client: client, headers: headers}
    end

    test "a new password stops the old one at once", %{client: client, headers: headers} do
      elsewhere!(client, password_hash: Bcrypt.hash_pwd_salt("another password"))
      assert {:error, _} = Authenticator.authenticate(headers, "203.0.113.9")

      assert {:ok, _, _} =
               Authenticator.authenticate(basic(client, "another password"), "203.0.113.9")
    end

    test "a deactivated client is refused at once", %{client: client, headers: headers} do
      elsewhere!(client, active: false)
      assert {:error, _} = Authenticator.authenticate(headers, "203.0.113.9")
    end

    test "a deleted client is refused at once", %{client: client, headers: headers} do
      Alternera.Repo.query!("DELETE FROM clients WHERE id = $1", [Ecto.UUID.dump!(client.id)])
      assert {:error, _} = Authenticator.authenticate(headers, "203.0.113.9")
    end

    test "a client of a disabled tenant is refused at once", %{tenant: tenant, headers: headers} do
      Alternera.Repo.query!("UPDATE tenants SET disabled = true WHERE id = $1", [
        Ecto.UUID.dump!(tenant.id)
      ])

      assert {:error, _} = Authenticator.authenticate(headers, "203.0.113.9")
    end

    test "a sign-in that now needs more than the password is refused at once", ctx do
      elsewhere!(ctx.client, auth_methods: [:password, :client_cert], auth_match: :all)
      assert {:error, _} = Authenticator.authenticate(ctx.headers, "203.0.113.9")
    end

    test "a password sign-in switched off stops at once", %{client: client, headers: headers} do
      elsewhere!(client, auth_methods: [:api_key])
      assert {:error, _} = Authenticator.authenticate(headers, "203.0.113.9")
    end
  end
end
