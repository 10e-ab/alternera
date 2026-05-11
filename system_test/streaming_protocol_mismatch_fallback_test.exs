Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingProtocolMismatchFallbackTest do
  @moduledoc """
  T025 — Acceptance Scenario 10 (spec § 023-streaming-proxy, FR-030 / FR-032).

  Given a tenant has streaming proxy enabled but their
  `allowed_outbound_protocols` excludes HTTP/2, when a client opens an
  HTTP/2 connection (post CONNECT-MITM with h2 ALPN), the PathSelector
  must decide `:legacy` with reason `:protocol_mismatch` and the
  connection must use parse-and-reserialize for its full lifetime.

  Verifies end-to-end:
    * Exchange recording carries `forwarding_mode: :parse_reserialize`
      for the H2-inbound + H1-only-outbound case (FR-030, FR-032).
    * Multiple streams on the same H2 connection all record
      `:parse_reserialize` — the fallback is connection-scoped, not
      per-request.

  The accompanying unit test
  `test/reactive_proxy/proxy/streaming/path_selector_test.exs` (T005)
  covers the telemetry emission directly. Capturing that telemetry from
  this system test would require cross-BEAM handler attachment (the
  proxy and the test runner are separate Erlang nodes), so we rely on
  the recording's `forwarding_mode` — which is the direct downstream
  consequence of the PathSelector `:legacy` decision — as proof.
  """
  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  setup _ctx do
    tenant = SystemTestHelper.get_system_test_tenant()

    # HTTPS 1.1 outbound only. Inbound default still includes :h2 so the
    # MITM TLS will negotiate h2 with the client — that is precisely the
    # mismatch we want to assert.
    {:ok, _} = SystemTestHelper.update_tenant_allowed_outbound_protocols(tenant, [:https1])
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()

      SystemTestHelper.update_tenant_allowed_outbound_protocols(
        tenant,
        [:http1, :https1, :h2c, :h2]
      )

      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant}
  end

  test "H2 inbound + H1-only outbound: connection falls back to parse-reserialize" do
    test_id = "streaming-mismatch-#{System.unique_integer([:positive])}"

    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    {conn, response} = h2_round_trip(upstream_port, "/mismatch", test_id)

    assert response.status == 200,
           "Expected 200 from upstream via legacy path, got: #{inspect(response)}"

    Mint.HTTP2.close(conn)
    _ = Task.await(server_task, 10_000)

    exchange = wait_for_recording(test_id, 10_000)
    assert exchange != nil, "Exchange not recorded for test_id #{test_id}"

    assert exchange.forwarding_mode == :parse_reserialize, """
    Expected :parse_reserialize forwarding (protocol mismatch fallback per FR-032),
    got #{inspect(exchange.forwarding_mode)}.
    """
  end

  test "multiple H2 streams on same connection all use legacy (full-lifetime fallback)" do
    test_id_1 = "streaming-mismatch-life-1-#{System.unique_integer([:positive])}"
    test_id_2 = "streaming-mismatch-life-2-#{System.unique_integer([:positive])}"

    {upstream_port, upstream_task} = start_tls_multi_accept_upstream(2)

    {:ok, conn} = open_h2_conn(upstream_port)

    {conn, resp1} = send_h2_request(conn, upstream_port, "/mismatch-life-1", test_id_1)
    assert resp1.status == 200, "Stream 1 failed: #{inspect(resp1)}"

    {conn, resp2} = send_h2_request(conn, upstream_port, "/mismatch-life-2", test_id_2)
    assert resp2.status == 200, "Stream 2 failed: #{inspect(resp2)}"

    Mint.HTTP2.close(conn)
    _ = Task.await(upstream_task, 15_000)

    Enum.each([test_id_1, test_id_2], fn tid ->
      exchange = wait_for_recording(tid, 10_000)
      assert exchange != nil, "Exchange not recorded for test_id #{tid}"

      assert exchange.forwarding_mode == :parse_reserialize, """
      Expected :parse_reserialize for #{tid} (full-lifetime fallback),
      got #{inspect(exchange.forwarding_mode)}.
      """
    end)
  end

  # --- H2 client helpers (Mint over CONNECT-MITM) -------------------------

  defp h2_round_trip(upstream_port, path, test_id) do
    {:ok, conn} = open_h2_conn(upstream_port)
    {conn, response} = send_h2_request(conn, upstream_port, path, test_id)
    {conn, response}
  end

  defp open_h2_conn(upstream_port) do
    case BF.connect_https_proxy("localhost", upstream_port, alpn: ["h2"]) do
      {:ok, ssl_sock} ->
        # Pass :https (not :ssl) — Mint sets the `:scheme` pseudo-header from
        # this atom (Atom.to_string/1), and the proxy needs to see "https" to
        # pick the TLS outbound protocol family.
        case Mint.HTTP2.initiate(:https, ssl_sock, "localhost", upstream_port, mode: :passive) do
          {:ok, conn} -> {:ok, conn}
          {:error, reason} -> flunk("Mint.HTTP2.initiate failed: #{inspect(reason)}")
        end

      {:error, reason} ->
        flunk("CONNECT-MITM tunnel failed: #{inspect(reason)}")
    end
  end

  defp send_h2_request(conn, upstream_port, path, test_id) do
    {:ok, conn, ref} =
      Mint.HTTP2.request(
        conn,
        "GET",
        path,
        [
          {"host", "localhost:#{upstream_port}"},
          {"user-agent", "StreamingMismatch/1.0"},
          {"x-test-request-id", test_id}
        ],
        nil
      )

    drain_response(conn, ref, %{status: nil, headers: [], body: ""}, 10_000)
  end

  defp drain_response(conn, ref, acc, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_drain_response(conn, ref, acc, deadline)
  end

  defp do_drain_response(conn, ref, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      flunk("Timed out draining H2 response for ref #{inspect(ref)}; partial: #{inspect(acc)}")
    end

    case Mint.HTTP2.recv(conn, 0, remaining) do
      {:ok, conn, responses} ->
        {acc, done?} = apply_responses(responses, ref, acc, false)

        if done? do
          {conn, acc}
        else
          do_drain_response(conn, ref, acc, deadline)
        end

      {:error, _conn, reason, _responses} ->
        flunk("Mint.HTTP2.recv failed: #{inspect(reason)}")
    end
  end

  defp apply_responses([], _ref, acc, done?), do: {acc, done?}

  defp apply_responses([{:status, ref, status} | rest], ref, acc, done?),
    do: apply_responses(rest, ref, %{acc | status: status}, done?)

  defp apply_responses([{:headers, ref, headers} | rest], ref, acc, done?),
    do: apply_responses(rest, ref, %{acc | headers: acc.headers ++ headers}, done?)

  defp apply_responses([{:data, ref, chunk} | rest], ref, acc, done?),
    do: apply_responses(rest, ref, %{acc | body: acc.body <> chunk}, done?)

  defp apply_responses([{:done, ref} | rest], ref, acc, _done?),
    do: apply_responses(rest, ref, acc, true)

  defp apply_responses([_other | rest], ref, acc, done?),
    do: apply_responses(rest, ref, acc, done?)

  # --- Multi-accept TLS upstream ------------------------------------------
  #
  # Accepts up to `n` separate TLS connections, replies 200 OK on each.
  # The full-lifetime test sends two H2 streams; on the parse-reserialize
  # path each upstream request may produce its own outbound TLS connection
  # depending on whether the upstream pool reuses.

  defp start_tls_multi_accept_upstream(n) do
    {cert_der, key_entry} = self_signed_cert("localhost")

    {:ok, listen} =
      :ssl.listen(0, [
        :binary,
        {:active, false},
        {:reuseaddr, true},
        {:ip, {127, 0, 0, 1}},
        {:cert, cert_der},
        {:key, key_entry},
        {:alpn_preferred_protocols, ["http/1.1"]}
      ])

    {:ok, {_ip, port}} = :ssl.sockname(listen)
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})
        Enum.each(1..n, fn _ -> accept_and_serve_one(listen) end)
        :ssl.close(listen)
        :ok
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    {port, task}
  end

  defp accept_and_serve_one(listen) do
    with {:ok, sock} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(sock, [], 5_000),
         :ok <- recv_one_h1_request(ssl_sock, <<>>, 10_000) do
      body = "OK"
      response = "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <> body
      _ = :ssl.send(ssl_sock, response)
      Process.sleep(20)
      :ssl.close(ssl_sock)
      :ok
    else
      _err -> :ok
    end
  end

  defp recv_one_h1_request(sock, acc, timeout) do
    if :binary.match(acc, "\r\n\r\n") != :nomatch do
      :ok
    else
      case :ssl.recv(sock, 0, timeout) do
        {:ok, more} -> recv_one_h1_request(sock, acc <> more, timeout)
        {:error, _} -> :error
      end
    end
  end

  defp self_signed_cert(cn) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=#{cn}", validity: 365)
    {X509.Certificate.to_der(cert), {:ECPrivateKey, X509.PrivateKey.to_der(key)}}
  end

  # --- Recording lookup ----------------------------------------------------

  defp wait_for_recording(test_id, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(test_id, deadline)
  end

  defp do_wait(test_id, deadline) do
    case query_by_test_id(test_id) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(100)
          do_wait(test_id, deadline)
        else
          nil
        end

      ex ->
        ex
    end
  end

  defp query_by_test_id(test_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^@tenant_id)
         |> Ash.Query.filter(
           fragment("? @> ?", request_headers, ^%{"x-test-request-id" => test_id})
         )
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: @tenant_id) do
      {:ok, [ex]} -> ex
      _ -> nil
    end
  end
end

ExUnit.run()
