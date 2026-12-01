defmodule AlterneraProxy.Settings.PoolSettingsTest do
  @moduledoc """
  Pool settings accessors with global default fallback. The key set is the
  one the streaming proxy reads per tenant — every key here has a reader.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H1ConnectionPool
  alias AlterneraProxy.Settings
  alias AlterneraProxy.Settings.Defaults

  @keys [
    :streaming_h1_pool_size,
    :http1_pool_timeout_ms,
    :http1_idle_timeout_ms,
    :http2_max_connections_per_host,
    :http2_busy_threshold,
    :http2_fallback_to_http1,
    :http2_idle_timeout_ms,
    :read_timeout_ms,
    :inbound_body_min_rate_bytes_per_sec,
    :inbound_http2_max_concurrent_streams,
    :upstream_connect_timeout_ms
  ]

  describe "the H2→H1 bridge's pool checkout wait" do
    alias AlterneraProxy.Proxy.Streaming.Bridge.H2ToH1Translator

    # The bridge and the H1 path wait the same time: a hard-coded fallback
    # here made a tenant with no `http1_pool_timeout_ms` wait 5 s on one and
    # the installation's default on the other.
    test "is the installation's default for a tenant that sets none" do
      default = Defaults.pool_defaults().http1_pool_timeout_ms

      assert H2ToH1Translator.checkout_timeout_from(tenant_id: Ecto.UUID.generate()) == default
      assert H2ToH1Translator.checkout_timeout_from([]) == default
      assert default == Settings.get_pool_setting(nil, :http1_pool_timeout_ms)
    end
  end

  describe "pool_defaults/0" do
    test "returns a map with exactly the pool settings the proxy reads" do
      defaults = Defaults.pool_defaults()

      assert Enum.sort(Map.keys(defaults)) == Enum.sort(@keys)
    end

    test "the retired legacy-pool knobs have no global default any more" do
      defaults = Defaults.pool_defaults()

      for key <- [
            :http1_pool_size,
            :http2_call_timeout_ms,
            :http2_queue_timeout_ms,
            :http2_retry_max_attempts,
            :http2_retry_wait_increment_ms
          ] do
        refute Map.has_key?(defaults, key), "#{key} still has a default"
      end
    end

    test "streaming_h1_pool_size defaults to the pool module's constant" do
      assert Defaults.pool_defaults().streaming_h1_pool_size == H1ConnectionPool.default_size()
      assert Defaults.pool_defaults().streaming_h1_pool_size == 16
    end

    test "inbound_body_min_rate_bytes_per_sec defaults to 500 B/s (Apache MinRate-style floor)" do
      assert Defaults.pool_defaults().inbound_body_min_rate_bytes_per_sec == 500
      assert Defaults.inbound_body_min_rate_bytes_per_sec() == 500
    end

    test "upstream_connect_timeout_ms has sensible default (10000)" do
      defaults = Defaults.pool_defaults()
      assert defaults.upstream_connect_timeout_ms == 10_000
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

    test "http2_fallback_to_http1 defaults to true" do
      assert Defaults.pool_defaults().http2_fallback_to_http1 == true
    end

    test "http2_idle_timeout_ms matches the holder's own 30 s idle close" do
      assert Defaults.pool_defaults().http2_idle_timeout_ms == 30_000
    end

    test "read_timeout_ms has sensible default (60000)" do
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
    test "http1_idle_timeout_ms/0 returns default value" do
      assert Defaults.http1_idle_timeout_ms() == 10_000
    end
  end

  describe "get_pool_config/1" do
    test "returns a map with exactly the pool settings the proxy reads" do
      # Using a non-existent tenant should return all defaults
      config = Settings.get_pool_config("non-existent-tenant")

      assert Enum.sort(Map.keys(config)) == Enum.sort(@keys)
    end

    test "returns global defaults when tenant has no custom settings" do
      config = Settings.get_pool_config("non-existent-tenant")
      defaults = Defaults.pool_defaults()

      assert config == defaults
    end
  end

  describe "get_pool_setting/2" do
    test "returns default value for streaming_h1_pool_size" do
      value = Settings.get_pool_setting("non-existent-tenant", :streaming_h1_pool_size)
      defaults = Defaults.pool_defaults()
      assert value == defaults.streaming_h1_pool_size
    end

    test "returns default value for http2_busy_threshold" do
      value = Settings.get_pool_setting("non-existent-tenant", :http2_busy_threshold)
      assert value == 0.8
    end

    test "returns default value for read_timeout_ms" do
      value = Settings.get_pool_setting("non-existent-tenant", :read_timeout_ms)
      assert value == 60_000
    end

    test "a nil tenant gets the defaults too" do
      assert Settings.get_pool_setting(nil, :http2_max_connections_per_host) == 20
      assert Settings.get_pool_setting(nil, :http2_fallback_to_http1) == true
    end
  end

  describe "pool_setting_keys/0" do
    test "returns exactly the pool settings the proxy reads" do
      assert Enum.sort(Settings.pool_setting_keys()) == Enum.sort(@keys)
    end
  end
end
