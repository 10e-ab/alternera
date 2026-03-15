defmodule ReactiveProxy.Proxy.InboundH2MaxStreamsTest do
  @moduledoc """
  Unit tests for per-tenant inbound_http2_max_concurrent_streams enforcement.

  Tests the settings layer (tenant setting → SettingsCache → get_pool_setting)
  and the Http2Handler SETTINGS frame generation with tenant-specific values.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.Http2Handler
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.SettingsCache

  # ── Settings layer tests ───────────────────────────────────────────────

  describe "inbound_http2_max_concurrent_streams setting" do
    setup do
      {:ok, tenant} =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "H2 Streams Test #{System.unique_integer()}"
        })
        |> Ash.create(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      {:ok, tenant: tenant}
    end

    test "defaults to global default when tenant has no custom setting", %{tenant: tenant} do
      value = Settings.get_pool_setting(tenant.id, :inbound_http2_max_concurrent_streams)
      global_default = Defaults.inbound_http2_max_concurrent_streams()

      assert value == global_default
      assert is_integer(value)
      assert value > 0
    end

    test "returns tenant-specific value when set", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 5
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      assert Settings.get_pool_setting(tenant.id, :inbound_http2_max_concurrent_streams) == 5
    end

    test "nil value falls back to global default", %{tenant: tenant} do
      # Set to 5 first
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 5
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)
      assert Settings.get_pool_setting(tenant.id, :inbound_http2_max_concurrent_streams) == 5

      # Set back to nil — should revert to default
      {:ok, reverted} =
        updated
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: nil
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, reverted)

      assert Settings.get_pool_setting(tenant.id, :inbound_http2_max_concurrent_streams) ==
               Defaults.inbound_http2_max_concurrent_streams()
    end

    test "included in get_pool_config map", %{tenant: tenant} do
      config = Settings.get_pool_config(tenant.id)

      assert Map.has_key?(config, :inbound_http2_max_concurrent_streams)

      assert config.inbound_http2_max_concurrent_streams ==
               Defaults.inbound_http2_max_concurrent_streams()
    end

    test "custom value included in get_pool_config map", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 42
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      config = Settings.get_pool_config(tenant.id)
      assert config.inbound_http2_max_concurrent_streams == 42
    end

    test "rejects values below minimum (1)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 0
        })
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "rejects values above maximum (1000)", %{tenant: tenant} do
      result =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 1001
        })
        |> Ash.update(authorize?: false)

      assert match?({:error, _}, result)
    end

    test "cached in SettingsCache after sync update", %{tenant: tenant} do
      {:ok, updated} =
        tenant
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          inbound_http2_max_concurrent_streams: 42
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, updated)

      cached = SettingsCache.get_settings(tenant.id)
      assert cached.inbound_http2_max_concurrent_streams == 42
    end
  end

  # ── SETTINGS frame generation tests ────────────────────────────────────

  describe "build_settings_frame/1 with tenant values" do
    test "frame includes tenant's max_concurrent_streams value" do
      frame = Http2Handler.build_settings_frame(5)

      settings = parse_settings_frame(frame)

      # 0x03 = SETTINGS_MAX_CONCURRENT_STREAMS
      assert settings[0x03] == 5
    end

    test "frame includes default when no override given" do
      frame = Http2Handler.build_settings_frame()

      settings = parse_settings_frame(frame)

      assert Map.has_key?(settings, 0x03)
      assert is_integer(settings[0x03])
      assert settings[0x03] > 0
    end

    test "frame with low tenant limit produces valid HTTP/2 SETTINGS" do
      frame = Http2Handler.build_settings_frame(1)

      # Parse frame header
      <<length::24, type::8, flags::8, _reserved::1, stream_id::31, payload::binary>> = frame

      # Type 0x04 = SETTINGS
      assert type == 0x04
      # Flags should be 0 (not ACK)
      assert flags == 0
      # Stream ID must be 0
      assert stream_id == 0
      # Payload length matches
      assert byte_size(payload) == length

      settings = parse_settings(payload)
      assert settings[0x03] == 1
    end

    test "frame with high tenant limit produces valid value" do
      frame = Http2Handler.build_settings_frame(1000)

      settings = parse_settings_frame(frame)
      assert settings[0x03] == 1000
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  defp parse_settings_frame(frame) do
    <<_length::24, 0x04::8, _flags::8, _stream_id::32, payload::binary>> = frame
    parse_settings(payload)
  end

  defp parse_settings(<<>>, acc), do: acc

  defp parse_settings(<<id::16, value::32, rest::binary>>, acc),
    do: parse_settings(rest, Map.put(acc, id, value))

  defp parse_settings(payload), do: parse_settings(payload, %{})
end
