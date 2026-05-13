defmodule ReactiveProxy.Proxy.Streaming.OutboundProtocolResolverTest do
  @moduledoc """
  Contract test for `ReactiveProxy.Proxy.Streaming.OutboundProtocolResolver`
  (feature 024 T002).

  The module under test does not exist yet; T007 will create it per
  `specs/024-streaming-bridging/contracts/outbound-protocol-resolver.md`.
  Until T007 lands, these tests fail to compile — that is the intended TDD
  failure for T002.

  Coverage:
    * Pure decision paths (cache hit, no-allowed-protocol error) — run by default
    * Attempt-and-retry paths — tagged `:network` (exercise real local TCP
      sockets; require T007's connector glue to be in place to run)
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.ProtocolCache
  alias ReactiveProxy.Proxy.Streaming.OutboundProtocolResolver

  @table :http_protocol_cache

  setup do
    ProtocolCache.clear_cache()
    :ok
  end

  defp opts(overrides) do
    Keyword.merge(
      [
        outbound_protocol_preference: :auto,
        allowed_outbound_protocols_set: MapSet.new([:http1, :https1, :h2c, :h2]),
        connect_timeout_ms: 1_000
      ],
      overrides
    )
  end

  defp seed_cache(tenant_id, scheme, host, port, protocol, source \\ :detected) do
    now = System.monotonic_time(:millisecond)
    expires = now + 86_400_000

    :ets.insert(
      @table,
      {{tenant_id, host, port, scheme}, {protocol, now, expires, source}}
    )
  end

  describe "resolve/5 — pure decision paths" do
    test "returns {:ok, protocol, :cache_hit} when cache has a fresh entry" do
      seed_cache("tenant-CH", :https, "cached.test", 443, :http1)

      assert {:ok, :https1, :cache_hit} =
               OutboundProtocolResolver.resolve(
                 "tenant-CH",
                 :https,
                 "cached.test",
                 443,
                 opts([])
               )
    end

    test "cache HTTP/2 observation maps to :h2 for HTTPS scheme" do
      seed_cache("tenant-CH2", :https, "h2-cached.test", 443, :http2)

      assert {:ok, :h2, :cache_hit} =
               OutboundProtocolResolver.resolve(
                 "tenant-CH2",
                 :https,
                 "h2-cached.test",
                 443,
                 opts([])
               )
    end

    test "cache HTTP/2 observation maps to :h2c for HTTP scheme" do
      seed_cache("tenant-H2C", :http, "h2c-cached.test", 8080, :http2)

      assert {:ok, :h2c, :cache_hit} =
               OutboundProtocolResolver.resolve(
                 "tenant-H2C",
                 :http,
                 "h2c-cached.test",
                 8080,
                 opts([])
               )
    end

    test "cache HTTP/1 observation maps to :http1 for HTTP scheme" do
      seed_cache("tenant-H1", :http, "h1-cached.test", 80, :http1)

      assert {:ok, :http1, :cache_hit} =
               OutboundProtocolResolver.resolve(
                 "tenant-H1",
                 :http,
                 "h1-cached.test",
                 80,
                 opts([])
               )
    end

    test "tenant-key isolation: tenant A's cache entry does NOT serve tenant B" do
      seed_cache("tenant-A", :https, "iso.test", 443, :http1)

      # Tenant B has no entry. With network attempt unavailable in this unit
      # test, we accept either:
      #   - cache miss surfaced as a non-:cache_hit result (e.g. :all_attempts_failed)
      #   - successful resolution from some other path
      # The negative assertion is the contract: tenant B MUST NOT receive
      # tenant A's cached :https1 via :cache_hit.
      case OutboundProtocolResolver.resolve(
             "tenant-B",
             :https,
             "iso.test",
             443,
             opts([])
           ) do
        {:ok, _, :cache_hit} ->
          flunk("tenant B saw a cache hit from tenant A — tenant isolation broken")

        _ ->
          :ok
      end
    end
  end

  describe "resolve/5 — validation errors" do
    test "{:error, :no_allowed_protocol} when allowed set is empty" do
      o = opts(allowed_outbound_protocols_set: MapSet.new([]))

      assert {:error, :no_allowed_protocol} =
               OutboundProtocolResolver.resolve("tenant", :https, "any.test", 443, o)
    end

    test "{:error, :no_allowed_protocol} for HTTPS when only HTTP-scheme protocols allowed" do
      o = opts(allowed_outbound_protocols_set: MapSet.new([:http1, :h2c]))

      assert {:error, :no_allowed_protocol} =
               OutboundProtocolResolver.resolve("tenant", :https, "any.test", 443, o)
    end

    test "{:error, :no_allowed_protocol} for HTTP when only HTTPS-scheme protocols allowed" do
      o = opts(allowed_outbound_protocols_set: MapSet.new([:https1, :h2]))

      assert {:error, :no_allowed_protocol} =
               OutboundProtocolResolver.resolve("tenant", :http, "any.test", 80, o)
    end
  end

  describe "resolve/5 — telemetry" do
    setup do
      test_pid = self()
      ref = make_ref()

      handler_id = {__MODULE__, ref}

      :telemetry.attach(
        handler_id,
        [:reactive_proxy, :streaming, :outbound_protocol, :resolved],
        fn event, measurements, metadata, _ ->
          send(test_pid, {ref, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {:ok, ref: ref}
    end

    test "emits :resolved event with :cache_hit source on cache hit", %{ref: ref} do
      seed_cache("tenant-TH", :https, "telemetry.test", 443, :http2)

      assert {:ok, :h2, :cache_hit} =
               OutboundProtocolResolver.resolve(
                 "tenant-TH",
                 :https,
                 "telemetry.test",
                 443,
                 opts([])
               )

      assert_receive {^ref, [:reactive_proxy, :streaming, :outbound_protocol, :resolved],
                      _measurements, metadata}

      assert metadata.tenant_id == "tenant-TH"
      assert metadata.host == "telemetry.test"
      assert metadata.port == 443
      assert metadata.scheme == :https
      assert metadata.protocol == :h2
      assert metadata.source == :cache_hit
    end
  end

  describe "resolve/5 — attempt-and-retry (network)" do
    @describetag :network

    test "cold miss with H2 preference + H2 upstream populates cache with :cache_miss_attempt" do
      flunk("T007 to implement: requires local h2 mock upstream")
    end

    test "cold miss with H2 preference + H1-only upstream retries to H1 with :cache_miss_retry" do
      flunk("T007 to implement: requires local h1-only mock upstream")
    end

    test "single allowed protocol + matching upstream succeeds without retry" do
      flunk("T007 to implement: requires local mock upstream")
    end

    test "single allowed protocol + mismatched upstream returns {:error, :all_attempts_failed}" do
      flunk("T007 to implement: requires local mock upstream refusing the protocol")
    end

    test "cache TTL expiration triggers re-attempt" do
      flunk("T007 to implement: requires controllable TTL and a mock upstream")
    end
  end
end
