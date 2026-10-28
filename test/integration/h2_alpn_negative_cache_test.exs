defmodule AlterneraProxy.Proxy.Streaming.H2AlpnNegativeCacheTest do
  @moduledoc """
  Negative cache for upstream ALPN discovery
  (`AlterneraProxy.Proxy.Streaming.H2AlpnCache`).

  Problem being pinned: every inbound-H2 request to an upstream that only
  speaks HTTP/1.1 paid a FULL upstream TLS handshake in
  `H2ConnectionHolder.acquire/5` just to rediscover `{:alpn_negotiated_other,
  "http/1.1"}` before falling back to the H2→H1 bridge — one wasted
  handshake and one info log line per request (the acquire coordinator only
  dedupes CONCURRENT acquires, not sequential ones).

  Contract:

    * first acquire dials, fails with the real ALPN error, and marks the
      6-tuple holder key as no-h2 for a TTL
    * subsequent acquires within the TTL return
      `{:error, {:alpn_no_h2_cached, original_reason}}` WITHOUT dialing
      (proved by the upstream's handshake-event count)
    * after the TTL a fresh dial happens (an upstream that later enables
      h2 is picked up)

  Real `:ssl` upstream (MtlsFixtures.mtls_server, ALPN pinned to
  http/1.1), so this is an integration test: run with
  `mix test test/integration/h2_alpn_negative_cache_test.exs --include integration`.
  """
  use AlterneraProxy.DataCase, async: false
  @moduletag :integration

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.Streaming.H2AlpnCache
  alias AlterneraProxy.Proxy.Streaming.H2ConnectionHolder
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  setup do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()

    # Our in-test server's cert is self-signed for localhost — skip our
    # verification of it (same pattern as upstream_mtls_handshake_test.exs).
    {:ok, tenant} =
      Tenant.update(
        tenant,
        %{ssl_skip_verification_hostnames: ["localhost"]},
        authorize?: false
      )

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    H2AlpnCache.clear()
    on_exit(fn -> H2AlpnCache.clear() end)

    {:ok, fx: fx, tenant: tenant}
  end

  defp h1_only_server do
    server = MtlsFixtures.mtls_server(client_auth: :none, alpn: ["http/1.1"])
    on_exit(server.stop)
    server
  end

  defp handshake_count(server), do: length(server.events.())

  # The server records handshake events from its own spawned acceptor
  # processes — under full-suite load they can land moments AFTER the
  # client-side acquire returns. Poll up to 1s for the expected count
  # before asserting on it.
  defp await_handshakes(server, expected, waited_ms \\ 0) do
    cond do
      handshake_count(server) >= expected ->
        assert handshake_count(server) == expected

      waited_ms >= 1_000 ->
        assert handshake_count(server) == expected

      true ->
        Process.sleep(25)
        await_handshakes(server, expected, waited_ms + 25)
    end
  end

  # Negative assertion ("no NEW handshakes") can't poll for arrival —
  # give any stray in-flight handshake a moment to land, then check.
  defp assert_no_new_handshakes(server, expected) do
    Process.sleep(75)
    assert handshake_count(server) == expected
  end

  defp acquire(tenant, port) do
    H2ConnectionHolder.acquire(tenant.id, "localhost", port, :https, connect_timeout_ms: 5_000)
  end

  test "second acquire within the TTL is answered from the cache without a dial", %{
    tenant: tenant
  } do
    server = h1_only_server()

    assert {:error, {:alpn_negotiated_other, "http/1.1"} = original} =
             acquire(tenant, server.port)

    await_handshakes(server, 1)

    assert {:error, {:alpn_no_h2_cached, ^original}} = acquire(tenant, server.port)
    assert {:error, {:alpn_no_h2_cached, ^original}} = acquire(tenant, server.port)

    # No further handshakes: the cache answered.
    assert_no_new_handshakes(server, 1)
  end

  test "after the TTL expires a fresh dial happens", %{tenant: tenant} do
    prev = Application.fetch_env(:alternera_proxy, :h2_alpn_no_h2_ttl_ms)
    Application.put_env(:alternera_proxy, :h2_alpn_no_h2_ttl_ms, 150)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:alternera_proxy, :h2_alpn_no_h2_ttl_ms, v)
        :error -> Application.delete_env(:alternera_proxy, :h2_alpn_no_h2_ttl_ms)
      end
    end)

    server = h1_only_server()

    assert {:error, {:alpn_negotiated_other, "http/1.1"}} = acquire(tenant, server.port)
    assert {:error, {:alpn_no_h2_cached, _}} = acquire(tenant, server.port)
    assert_no_new_handshakes(server, 1)

    Process.sleep(250)

    # Entry expired — the real dial (and the real error) is back.
    assert {:error, {:alpn_negotiated_other, "http/1.1"}} = acquire(tenant, server.port)
    await_handshakes(server, 2)
  end

  test "the cache is per-key: a different port dials fresh", %{tenant: tenant} do
    server_a = h1_only_server()
    server_b = h1_only_server()

    assert {:error, {:alpn_negotiated_other, _}} = acquire(tenant, server_a.port)
    assert {:error, {:alpn_no_h2_cached, _}} = acquire(tenant, server_a.port)

    # Different key — must NOT be answered by server_a's entry.
    assert {:error, {:alpn_negotiated_other, _}} = acquire(tenant, server_b.port)
    await_handshakes(server_b, 1)
  end

  test "clear/0 empties the cache", %{tenant: tenant} do
    server = h1_only_server()

    assert {:error, {:alpn_negotiated_other, _}} = acquire(tenant, server.port)
    assert {:error, {:alpn_no_h2_cached, _}} = acquire(tenant, server.port)

    H2AlpnCache.clear()

    assert {:error, {:alpn_negotiated_other, _}} = acquire(tenant, server.port)
    await_handshakes(server, 2)
  end
end
