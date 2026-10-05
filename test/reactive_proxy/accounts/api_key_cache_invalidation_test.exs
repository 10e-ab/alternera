defmodule ReactiveProxy.Accounts.ApiKeyCacheInvalidationTest do
  @moduledoc """
  `CachedApiKeyAuth` caches successful API key authentications for
  `api_key_cache_ttl_ms` (60s by default). Nothing invalidated that cache —
  entries were only dropped when a later lookup happened to find them expired —
  so deleting or disabling a key left it authenticating for the rest of the
  minute.

  Invalidation is by user, not by key: the cache is keyed on the raw API key,
  which never reaches the database (only a hash is stored), so a revoked key
  cannot be located from the record.
  """
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers, only: [create_tenant: 1, create_user: 1, create_api_key: 2]

  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxyWeb.Plugs.CachedApiKeyAuth

  @table :mcp_api_key_cache

  setup do
    tenant = create_tenant(%{})
    user = create_user(%{current_tenant_id: tenant.id})
    api_key = create_api_key(user, tenant)

    ensure_table()
    :ets.delete_all_objects(@table)

    on_exit(fn ->
      if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    end)

    %{tenant: tenant, user: user, api_key: api_key}
  end

  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    end
  end

  # Mirrors CachedApiKeyAuth.cache_put/2: {raw_key, subject, inserted_at}. The
  # subject is the authenticated actor, which is what invalidation matches on.
  defp seed_cache(raw_key, user) do
    :ets.insert(
      @table,
      {CachedApiKeyAuth.cache_key(raw_key), user, System.monotonic_time(:millisecond)}
    )
  end

  defp cached?(raw_key),
    do: :ets.lookup(@table, CachedApiKeyAuth.cache_key(raw_key)) != []

  describe "invalidate_user/1" do
    test "clears every cached key for that user", ctx do
      seed_cache("apikey_one", ctx.user)
      seed_cache("apikey_two", ctx.user)

      :ok = CachedApiKeyAuth.invalidate_user(ctx.user.id)

      refute cached?("apikey_one")
      refute cached?("apikey_two")
    end

    test "leaves other users' entries alone", ctx do
      other = create_user(%{current_tenant_id: ctx.tenant.id})
      seed_cache("mine", ctx.user)
      seed_cache("theirs", other)

      :ok = CachedApiKeyAuth.invalidate_user(ctx.user.id)

      refute cached?("mine")
      assert cached?("theirs")
    end

    test "is a no-op for nil and for a missing table" do
      assert :ok = CachedApiKeyAuth.invalidate_user(nil)

      :ets.delete(@table)
      assert :ok = CachedApiKeyAuth.invalidate_user(Ecto.UUID.generate())
      ensure_table()
    end
  end

  describe "ApiKey mutations" do
    test "disabling a key drops the cached authentication", ctx do
      seed_cache("apikey_live", ctx.user)

      {:ok, _} =
        ctx.api_key
        |> Ash.Changeset.for_update(:update, %{disabled: true})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute cached?("apikey_live")
    end

    test "deleting a key drops the cached authentication", ctx do
      seed_cache("apikey_live", ctx.user)

      :ok = Ash.destroy(ctx.api_key, authorize?: false, tenant: ctx.tenant.id)

      refute cached?("apikey_live")
    end

    test "creating a key leaves the cache alone", ctx do
      # Nothing to invalidate — a brand-new key cannot already be cached — and
      # clearing here would needlessly re-query for the user's existing keys.
      seed_cache("apikey_live", ctx.user)

      _second = create_api_key(ctx.user, ctx.tenant)

      assert cached?("apikey_live")
    end
  end

  describe "User mutations" do
    test "disabling a user drops their cached API key authentications", ctx do
      # Bigger hammer than revoking one key: without this, every key the user
      # holds stayed valid for the rest of the TTL.
      seed_cache("apikey_live", ctx.user)

      {:ok, _} =
        ctx.user
        |> Ash.Changeset.for_update(:update_admin_status, %{disabled: true})
        |> Ash.update(authorize?: false)

      refute cached?("apikey_live")
    end

    test "revoking super-admin drops them too", ctx do
      seed_cache("apikey_live", ctx.user)

      {:ok, _} =
        ctx.user
        |> Ash.Changeset.for_update(:update_admin_status, %{is_super_admin: false})
        |> Ash.update(authorize?: false)

      refute cached?("apikey_live")
    end

    test "deleting a user drops their cached API key authentications", ctx do
      other = create_user(%{current_tenant_id: ctx.tenant.id})
      seed_cache("their_key", other)

      :ok = Ash.destroy(other, authorize?: false)

      refute cached?("their_key")
    end

    test "ordinary profile activity does NOT flush the cache", ctx do
      # record_sign_in, preference writes and tenant switching fire constantly
      # during normal UI use. Flushing on those would defeat the cache for
      # unrelated activity, which is why the hook is not on every update.
      seed_cache("apikey_live", ctx.user)

      {:ok, _} =
        ctx.user
        |> Ash.Changeset.for_update(:update_preferences, %{timezone: "Europe/Stockholm"})
        |> Ash.update(authorize?: false)

      assert cached?("apikey_live")

      {:ok, _} =
        ctx.user
        |> Ash.Changeset.for_update(:record_sign_in, %{})
        |> Ash.update(authorize?: false)

      assert cached?("apikey_live")
    end
  end

  describe "the ApiKey resource carries the hook" do
    test "so callers that never heard of the cache still invalidate", ctx do
      # The point of doing this at the resource: this update goes nowhere near
      # the LiveView or MCP layers.
      seed_cache("apikey_live", ctx.user)

      {:ok, _} =
        ApiKey
        |> Ash.get!(ctx.api_key.id, authorize?: false, tenant: ctx.tenant.id)
        |> Ash.Changeset.for_update(:update, %{name: "renamed"})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      refute cached?("apikey_live")
    end
  end
end
