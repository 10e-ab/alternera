defmodule AlterneraProxy.Pipelines.Store.LimitsTest do
  # Spec 062 (T003): container limits, then the StoreConfig row, then the
  # tenant's settings, then the defaults; tenant caps bound the rest.
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Store.Limits
  alias AlterneraProxy.Pipelines.Store.Ops
  alias AlterneraProxy.Pipelines.StoreConfig
  alias AlterneraProxy.Settings.Defaults

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    Limits.invalidate(tenant.id)
    %{tenant: tenant}
  end

  defp update_tenant!(tenant, attrs) do
    tenant
    |> Ash.Changeset.for_update(:update_store, attrs)
    |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(
      tenant.id,
      Ash.get!(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false)
    )
  end

  test "with nothing set, the defaults", %{tenant: t} do
    limits = Limits.resolve(t.id, {:named, "s"})

    assert limits.ttl_ms == Defaults.store_default_ttl_seconds() * 1000
    assert limits.max_entries == Defaults.store_max_entries()
    assert limits.max_value_bytes == Defaults.store_max_value_bytes()
    assert limits.max_bytes == Defaults.store_tenant_max_bytes()
    refute limits.secret
  end

  test "the tenant's settings, then the store's row, then the container", %{tenant: t} do
    update_tenant!(t, %{store_default_ttl_seconds: 60, store_max_entries: 500})
    assert %{ttl_ms: 60_000, max_entries: 500} = Limits.resolve(t.id, {:named, "s"})

    {:ok, _} =
      StoreConfig.upsert(t.id, "s", %{default_ttl_seconds: 10, max_entries: 50, secret: true},
        authorize?: false,
        tenant: t.id
      )

    assert %{ttl_ms: 10_000, max_entries: 50, secret: true} = Limits.resolve(t.id, {:named, "s"})

    # Another store keeps the tenant's values.
    assert %{ttl_ms: 60_000, max_entries: 500, secret: false} =
             Limits.resolve(t.id, {:named, "other"})

    assert %{ttl_ms: 5_000, max_entries: 7} =
             Limits.resolve(t.id, {:named, "s"}, %{"ttl" => 5, "max_entries" => 7})
  end

  test "a ttl of 0 never expires", %{tenant: t} do
    {:ok, _} =
      StoreConfig.upsert(t.id, "forever", %{default_ttl_seconds: 0},
        authorize?: false,
        tenant: t.id
      )

    assert %{ttl_ms: :infinity} = Limits.resolve(t.id, {:named, "forever"})
  end

  test "the tenant caps bound a store's own limits", %{tenant: t} do
    update_tenant!(t, %{store_tenant_max_bytes: 2_000_000, store_tenant_max_entries: 100})

    {:ok, _} =
      StoreConfig.upsert(t.id, "big", %{max_bytes: 9_000_000, max_entries: 5_000},
        authorize?: false,
        tenant: t.id
      )

    assert %{max_bytes: 2_000_000, max_entries: 100} = Limits.resolve(t.id, {:named, "big"})
  end

  test "a private cache store has no row: the tenant's values", %{tenant: t} do
    assert %{max_entries: max} = Limits.resolve(t.id, {:private, "p", "v1", "cache-1"})
    assert max == Defaults.store_max_entries()
  end

  describe "a change to a store's row" do
    # The changing node dropped its copy already; its Ring dropping it again,
    # whenever the message arrives, would throw away a copy read since, and
    # a process that cannot read the database (a script's) would then count
    # every store as secret.
    test "is not dropped a second time by this node's Ring", %{tenant: t} do
      ring = AlterneraProxy.Pipelines.Store.Ring

      # Held, the Ring reads its message only after the copy is read again,
      # as a busy one does.
      :ok = :sys.suspend(ring)

      try do
        {:ok, _} =
          StoreConfig.upsert(t.id, "plain", %{secret: false}, authorize?: false, tenant: t.id)

        refute Limits.secret?(t.id, {:named, "plain"})
      after
        :sys.resume(ring)
      end

      _ = :sys.get_state(ring)

      assert [{_tenant, %{"plain" => _row}, _at}] = :ets.lookup(:pipeline_store_limits, t.id)
    end

    test "on another node drops this node's copy", %{tenant: t} do
      refute Limits.secret?(t.id, {:named, "plain"})
      assert [_cached] = :ets.lookup(:pipeline_store_limits, t.id)

      send(
        AlterneraProxy.Pipelines.Store.Ring,
        {:store_configs_changed, t.id, :"elsewhere@127.0.0.1"}
      )

      _ = :sys.get_state(AlterneraProxy.Pipelines.Store.Ring)
      assert [] = :ets.lookup(:pipeline_store_limits, t.id)
    end
  end

  describe "when the store configs cannot be read" do
    # A tenant id that is not a uuid makes the read fail, as an outage does.
    test "every store counts as secret, and the failure is remembered" do
      bad = "not-a-uuid-#{System.unique_integer([:positive])}"

      assert Limits.secret?(bad, {:named, "s"})
      assert Limits.resolve(bad, {:named, "s"}).secret

      # Remembered for a few seconds, so an outage does not read on every write.
      assert [{^bad, :unavailable, _at}] = :ets.lookup(:pipeline_store_limits, bad)
    end
  end

  test "an initial value of false is kept, not replaced by the default" do
    assert {:error, :store_type_mismatch} =
             Ops.apply(:none, {:increment, 1}, %{
               create_if_missing: true,
               initial: false
             })
  end
end
