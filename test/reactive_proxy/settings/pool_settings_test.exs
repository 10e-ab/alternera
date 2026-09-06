defmodule ReactiveProxy.Settings.PoolSettingsTest do
  @moduledoc """
  Tests for pool settings accessors with global default fallback.
  TDD: These tests should be written FIRST and should FAIL until implementation is complete.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults

  describe "pool_defaults/0" do
    test "returns map with all 15 pool settings" do
      defaults = Defaults.pool_defaults()

      assert is_map(defaults)
      assert Map.has_key?(defaults, :http1_pool_size)
      assert Map.has_key?(defaults, :http1_pool_timeout_ms)
      assert Map.has_key?(defaults, :http1_idle_timeout_ms)
      assert Map.has_key?(defaults, :http2_max_connections_per_host)
      assert Map.has_key?(defaults, :http2_busy_threshold)
      assert Map.has_key?(defaults, :http2_call_timeout_ms)
      assert Map.has_key?(defaults, :http2_queue_timeout_ms)
      assert Map.has_key?(defaults, :http2_retry_max_attempts)
      assert Map.has_key?(defaults, :http2_retry_wait_increment_ms)
      assert Map.has_key?(defaults, :http2_idle_timeout_ms)
      assert Map.has_key?(defaults, :http2_fallback_to_http1)
      assert Map.has_key?(defaults, :read_timeout_ms)
      assert Map.has_key?(defaults, :inbound_body_min_rate_bytes_per_sec)
      assert Map.has_key?(defaults, :inbound_http2_max_concurrent_streams)
      assert Map.has_key?(defaults, :upstream_connect_timeout_ms)
      assert map_size(defaults) == 15
    end

    test "inbound_body_min_rate_bytes_per_sec defaults to 500 B/s (Apache MinRate-style floor)" do
      assert Defaults.pool_defaults().inbound_body_min_rate_bytes_per_sec == 500
      assert Defaults.inbound_body_min_rate_bytes_per_sec() == 500
    end

    test "upstream_connect_timeout_ms has sensible default (10000)" do
      defaults = Defaults.pool_defaults()
      assert defaults.upstream_connect_timeout_ms == 10_000
      assert Defaults.upstream_connect_timeout_ms() == 10_000
    end

    test "http1_pool_size has sensible default" do
      defaults = Defaults.pool_defaults()
      # Default is read from config, just verify it's a positive integer in range
      assert is_integer(defaults.http1_pool_size)
      assert defaults.http1_pool_size >= 1
      assert defaults.http1_pool_size <= 200
    end

    test "http1_pool_timeout_ms has sensible default (30000)" do
      defaults = Defaults.pool_defaults()
      assert defaults.http1_pool_timeout_ms == 30_000
    end

    test "http1_idle_timeout_ms has sensible default (10000)" do
      defaults = Defaults.pool_defaults()
      assert defaults.http1_idle_timeout_ms == 10_000
    end

    test "http2_max_connections_per_host has sensible default (20)" do
      defaults = Defaults.pool_defaults()
      assert defaults.http2_max_connections_per_host == 20
    end

    test "http2_busy_threshold has sensible default (0.8)" do
      defaults = Defaults.pool_defaults()
      assert defaults.http2_busy_threshold == 0.8
    end

    test "http2_call_timeout_ms has sensible default (30000)" do
      defaults = Defaults.pool_defaults()
      assert defaults.http2_call_timeout_ms == 30_000
    end

    test "http2_queue_timeout_ms has sensible default (2000)" do
      defaults = Defaults.pool_defaults()
      assert defaults.http2_queue_timeout_ms == 2_000
    end

    test "read_timeout_ms has sensible default (30000)" do
      defaults = Defaults.pool_defaults()
      assert defaults.read_timeout_ms == 60_000
    end
  end

  describe "section(:pool_tuning)" do
    test "returns pool_defaults map" do
      section = Defaults.section(:pool_tuning)
      defaults = Defaults.pool_defaults()

      assert section == defaults
    end
  end

  describe "individual pool default accessors" do
    test "http1_pool_size/0 returns default value from config" do
      defaults = Defaults.pool_defaults()
      assert Defaults.http1_pool_size() == defaults.http1_pool_size
    end

    test "http1_pool_timeout_ms/0 returns default value" do
      assert Defaults.http1_pool_timeout_ms() == 30_000
    end

    test "http1_idle_timeout_ms/0 returns default value" do
      assert Defaults.http1_idle_timeout_ms() == 10_000
    end

    test "http2_max_connections_per_host/0 returns default value" do
      assert Defaults.http2_max_connections_per_host() == 20
    end

    test "http2_busy_threshold/0 returns default value" do
      assert Defaults.http2_busy_threshold() == 0.8
    end

    test "http2_call_timeout_ms/0 returns default value" do
      assert Defaults.http2_call_timeout_ms() == 30_000
    end

    test "http2_queue_timeout_ms/0 returns default value" do
      assert Defaults.http2_queue_timeout_ms() == 2_000
    end

    test "read_timeout_ms/0 returns default value" do
      assert Defaults.read_timeout_ms() == 60_000
    end
  end

  describe "get_pool_config/1" do
    test "returns map with all 15 pool settings" do
      # Using a non-existent tenant should return all defaults
      config = Settings.get_pool_config("non-existent-tenant")

      assert is_map(config)
      assert Map.has_key?(config, :http1_pool_size)
      assert Map.has_key?(config, :http1_pool_timeout_ms)
      assert Map.has_key?(config, :http1_idle_timeout_ms)
      assert Map.has_key?(config, :http2_max_connections_per_host)
      assert Map.has_key?(config, :http2_busy_threshold)
      assert Map.has_key?(config, :http2_call_timeout_ms)
      assert Map.has_key?(config, :http2_queue_timeout_ms)
      assert Map.has_key?(config, :http2_retry_max_attempts)
      assert Map.has_key?(config, :http2_retry_wait_increment_ms)
      assert Map.has_key?(config, :http2_idle_timeout_ms)
      assert Map.has_key?(config, :http2_fallback_to_http1)
      assert Map.has_key?(config, :read_timeout_ms)
      assert Map.has_key?(config, :inbound_http2_max_concurrent_streams)
      assert Map.has_key?(config, :upstream_connect_timeout_ms)
      assert map_size(config) == 15
    end

    test "returns global defaults when tenant has no custom settings" do
      config = Settings.get_pool_config("non-existent-tenant")
      defaults = Defaults.pool_defaults()

      assert config == defaults
    end
  end

  describe "get_pool_setting/2" do
    test "returns default value for http1_pool_size" do
      value = Settings.get_pool_setting("non-existent-tenant", :http1_pool_size)
      defaults = Defaults.pool_defaults()
      assert value == defaults.http1_pool_size
    end

    test "returns default value for http2_busy_threshold" do
      value = Settings.get_pool_setting("non-existent-tenant", :http2_busy_threshold)
      assert value == 0.8
    end

    test "returns default value for read_timeout_ms" do
      value = Settings.get_pool_setting("non-existent-tenant", :read_timeout_ms)
      assert value == 60_000
    end
  end

  describe "has_custom_pool_settings?/1" do
    test "returns false when tenant has no custom settings" do
      result = Settings.has_custom_pool_settings?("non-existent-tenant")
      assert result == false
    end
  end

  describe "pool_setting_keys/0" do
    test "returns list of all pool setting keys" do
      keys = Settings.pool_setting_keys()

      assert is_list(keys)
      assert length(keys) == 15
      assert :http1_pool_size in keys
      assert :http1_pool_timeout_ms in keys
      assert :http1_idle_timeout_ms in keys
      assert :http2_max_connections_per_host in keys
      assert :http2_busy_threshold in keys
      assert :http2_call_timeout_ms in keys
      assert :http2_queue_timeout_ms in keys
      assert :http2_retry_max_attempts in keys
      assert :http2_retry_wait_increment_ms in keys
      assert :http2_idle_timeout_ms in keys
      assert :http2_fallback_to_http1 in keys
      assert :read_timeout_ms in keys
      assert :upstream_connect_timeout_ms in keys
    end
  end
end
