Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingProtocolCacheTenantIsolationTest do
  @moduledoc """
  Pins FR-009 — the outbound `ProtocolCache` MUST key ALPN observations
  by `{tenant_id, host, port, scheme}` so two tenants pointing at the
  same upstream cannot bleed each other's observed protocol.

  Pre-024 the key was `{host, port}`, which meant tenant X's TLS handshake
  to upstream U could populate a cache that tenant Y then read on its
  next request — even though Y's outbound TLS context (CA bundle,
  client cert, allowed_outbound_protocols) might disagree with the
  observation. Feature 024 added the tenant prefix; this file pins the
  schema across nodes (RPC into the running proxy's GenServer + ETS).

  ## Scope

  The test exercises the live cache GenServer on the proxy node — it
  RPCs into `ProtocolCache.store_protocol/6` / `get_protocol/4` /
  `clear_cache/4` and reads ETS via `:rpc.call(node, :ets, :lookup, …)`.
  It does NOT drive a real outbound request that would exercise the
  ALPN observation→cache write path. See `docs/024_ACCEPTANCE_LOG.md`
  § "FR-009 integration gap" for the reason: the writer
  (`Streaming.OutboundProtocolResolver.finalize_success/6`) currently
  has no production caller in this branch. The schema is correct and
  the GenServer + ETS are live; the integration to wire the resolver
  into the streaming path is a separate follow-up.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.SystemTest.SystemTestHelper

  @cache_table :http_protocol_cache
  @cache_module ReactiveProxy.Proxy.ProtocolCache

  defp proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"reactive_proxy@127.0.0.1"
      val -> String.to_atom(val)
    end
  end

  defp rpc(mod, fun, args), do: :rpc.call(proxy_node(), mod, fun, args)

  defp ets_lookup(key), do: rpc(:ets, :lookup, [@cache_table, key])

  defp ets_tab2list, do: rpc(:ets, :tab2list, [@cache_table])

  defp clear_cache, do: rpc(@cache_module, :clear_cache, [])

  defp clear_entry(tenant_id, scheme, host, port),
    do: rpc(@cache_module, :clear_cache, [tenant_id, scheme, host, port])

  defp store_protocol(tenant_id, scheme, host, port, protocol, source),
    do: rpc(@cache_module, :store_protocol, [tenant_id, scheme, host, port, protocol, source])

  defp get_protocol(scheme, host, port, tenant_id),
    do: rpc(@cache_module, :get_protocol, [scheme, host, port, tenant_id])

  setup_all do
    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running")

    # ETS-via-RPC needs the test BEAM in distributed mode and connected
    # to the proxy node. Bootstrap.start_distributed is idempotent.
    ReactiveProxy.SystemTest.Bootstrap.start_distributed()

    case Node.ping(proxy_node()) do
      :pong -> :ok
      :pang -> raise "Cannot ping proxy node #{inspect(proxy_node())}"
    end

    # Sanity: cache GenServer is running on the proxy node.
    case :rpc.call(proxy_node(), Process, :whereis, [@cache_module]) do
      pid when is_pid(pid) -> :ok
      other -> raise "ProtocolCache not registered on proxy node: #{inspect(other)}"
    end

    :ok
  end

  describe "FR-009 — schema: cache keys carry tenant_id" do
    test "two tenants pointing at the same host:port get independent cache entries" do
      tenant_x = SystemTestHelper.get_system_test_tenant()
      tenant_y = SystemTestHelper.get_system_test_tenant_2()
      refute tenant_x.id == tenant_y.id

      host = "fr-009-isolation.test.invalid"
      port = 9999

      # Start clean — clear any stale entries from prior runs of this
      # synthetic host:port.
      clear_entry(tenant_x.id, :https, host, port)
      clear_entry(tenant_y.id, :https, host, port)

      # Store opposite protocols for the same host:port under different
      # tenants. If the cache were keyed only on {host, port} the second
      # `store_protocol` would clobber the first.
      :ok = store_protocol(tenant_x.id, :https, host, port, :http1, :test)
      :ok = store_protocol(tenant_y.id, :https, host, port, :http2, :test)

      # Direct ETS inspection — confirms both 4-tuple keys coexist.
      tenant_x_id = tenant_x.id
      tenant_y_id = tenant_y.id

      assert [{{^tenant_x_id, ^host, ^port, :https}, {:http1, _, _, :test}}] =
               ets_lookup({tenant_x.id, host, port, :https}),
             "tenant X must have its own {tenant_id, host, port, :https} entry"

      assert [{{^tenant_y_id, ^host, ^port, :https}, {:http2, _, _, :test}}] =
               ets_lookup({tenant_y.id, host, port, :https}),
             "tenant Y must have its own {tenant_id, host, port, :https} entry"

      # Public API also gives the right per-tenant answer.
      assert get_protocol(:https, host, port, tenant_x.id) == :http1
      assert get_protocol(:https, host, port, tenant_y.id) == :http2

      # Clearing tenant X's entry leaves tenant Y's untouched.
      :ok = clear_entry(tenant_x.id, :https, host, port)

      # X is now a cache miss → returns :http2 optimistically for HTTPS.
      assert get_protocol(:https, host, port, tenant_x.id) == :http2,
             "after clearing X, X should miss and return :http2 optimistic"

      # Y is unaffected.
      assert get_protocol(:https, host, port, tenant_y.id) == :http2,
             "Y's :http2 store must survive X's clear"

      # And specifically, ETS still has Y's entry.
      assert [{{_, ^host, ^port, :https}, {:http2, _, _, :test}}] =
               ets_lookup({tenant_y.id, host, port, :https}),
             "clearing X's key must not delete Y's key"

      # Cleanup
      clear_entry(tenant_y.id, :https, host, port)
    end

    test "clear_cache(all) removes both tenants' entries simultaneously" do
      tenant_x = SystemTestHelper.get_system_test_tenant()
      tenant_y = SystemTestHelper.get_system_test_tenant_2()

      host = "fr-009-clear-all.test.invalid"
      port = 9998

      :ok = store_protocol(tenant_x.id, :https, host, port, :http1, :test)
      :ok = store_protocol(tenant_y.id, :https, host, port, :http2, :test)

      :ok = clear_cache()

      assert ets_lookup({tenant_x.id, host, port, :https}) == []
      assert ets_lookup({tenant_y.id, host, port, :https}) == []
    end
  end

  describe "FR-009 — resolver wiring (integration gap)" do
    test "writer (OutboundProtocolResolver) has no production caller in this branch" do
      # This test is a pin, not an assertion of behavior. It documents
      # the known integration gap: `ProtocolCache.store_protocol/6` is
      # called only from `OutboundProtocolResolver.finalize_success/6`,
      # and that module is not invoked from any production code path.
      # When the resolver gets wired into the streaming outbound flow
      # (likely under a later phase / follow-up), THIS test should fail
      # — that signals it is time to add the live-path assertion above
      # this comment.
      #
      # Validation: compile-time grep for any caller of the resolver
      # outside its own test file.

      lib_callers =
        "lib"
        |> Path.join("**/*.ex")
        |> Path.wildcard()
        |> Enum.reject(&String.ends_with?(&1, "outbound_protocol_resolver.ex"))
        |> Enum.filter(fn path ->
          File.read!(path) =~ ~r/OutboundProtocolResolver\b/
        end)

      assert lib_callers == [],
             """
             OutboundProtocolResolver now has production callers: #{inspect(lib_callers)}.
             Replace this pin with a real live-path test that drives an
             outbound HTTPS request from tenant X to a host:port and
             asserts the cache gets a {tenant_x.id, host, port, :https}
             entry — and that tenant Y's entry remains absent.
             """
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
