defmodule ReactiveProxy.SettingsCacheMergeTenantTest do
  @moduledoc """
  Contract tests for `SettingsCache.merge_tenant_settings/3`.

  The merge exists so `TenantFlags.refresh_for_tenant/1` can publish derived
  flags without replacing the whole cached entry: its tenant struct is read
  BEFORE a potentially long derived-flag update, so a full-snapshot write
  would silently revert any settings change that committed in between (this
  reverted `outbound_protocol_preference` mid-test-run and flipped requests
  off the H1→H2 bridge — flaky 502s against H2-only upstreams).
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers, only: [create_tenant: 1]

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.SettingsCache

  setup do
    %{tenant: create_tenant(%{outbound_protocol_preference: :http1})}
  end

  describe "merge_tenant_settings/3" do
    test "merges only the given keys, preserving concurrent settings writes",
         %{tenant: tenant} do
      # Cache the stale snapshot's era: preference :http1
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      # A concurrent settings write commits and syncs the cache (:http2),
      # AFTER the flags refresher already read its `tenant` snapshot above
      {:ok, updated_tenant} =
        Tenant.update(tenant, %{outbound_protocol_preference: :http2}, authorize?: false)

      SettingsCache.update_tenant_settings_sync(updated_tenant.id, updated_tenant)

      # The flags refresher now publishes its derived key with the STALE
      # snapshot as fallback — the merge must not revert the preference
      SettingsCache.merge_tenant_settings(
        tenant.id,
        %{body_inspection_required: true},
        tenant
      )

      :sys.get_state(SettingsCache.server_name())

      settings = SettingsCache.get_settings(tenant.id)
      assert settings[:body_inspection_required] == true
      assert settings[:outbound_protocol_preference] == :http2
    end

    test "inserts the full fallback snapshot when no entry is cached", %{tenant: tenant} do
      SettingsCache.invalidate_tenant_sync(tenant.id)
      assert SettingsCache.get_settings(tenant.id) == %{}

      SettingsCache.merge_tenant_settings(
        tenant.id,
        %{body_inspection_required: true},
        tenant
      )

      :sys.get_state(SettingsCache.server_name())

      settings = SettingsCache.get_settings(tenant.id)
      assert settings[:outbound_protocol_preference] == :http1
      assert settings[:body_inspection_required] == true
      assert map_size(settings) > 1
    end
  end
end
