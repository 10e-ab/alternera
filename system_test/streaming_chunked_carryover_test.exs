Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingChunkedCarryoverTest do
  @moduledoc """
  Regression for the chunked-response carryover ghost-502 bug
  (`byte_faithful_forward.ex`, May 2026).

  ## The bug

  When the entire upstream response (head + chunked body + `0\\r\\n\\r\\n`
  terminator) arrives in a single TCP recv at the proxy, BFF:

    1. Reads everything into `acc` via `read_response_head/2`.
    2. Splits into `head <> rest` and forwards `head <> rest` (whole
       response) to the inbound client.
    3. Calls `copy_chunked/4` with **empty** tail-window, ignoring the
       fact that `rest` already contains the chunked body + terminator.
    4. `copy_chunked` does another `recv` on the upstream, waiting for a
       terminator that has already been sent.
    5. Upstream has nothing more; keep-alive keeps the socket open.
    6. After upstream's idle timeout (~15s), the socket closes.
    7. BFF returns `{:error, {:relay_response, :closed}}`, takes the
       failure path → sends 502 to inbound + records 502.

  The client got the 200 OK + full body in step 2 (fast). The proxy then
  silently 502'd itself 15s later, poisoning the inbound's keep-alive
  state for the **next** request on the same connection.

  ## What this test asserts

  Two sequential HTTP/1.1 requests through one inbound TCP connection,
  with an upstream that bundles the chunked response in a single
  `:gen_tcp.send`:

    * Both client-side responses arrive within a few seconds (well under
      BFF's `@recv_timeout` of 30 s).
    * Both exchanges are recorded as **status 200** (not phantom 502).
    * The second request reuses the cached upstream socket (so the
      first request did NOT poison the connection state).

  The test forces the streaming H1 dispatch through `ByteFaithfulForward`
  (the path with the bug) by setting
  `Application.put_env(:reactive_proxy, :streaming_h1_via_pool, false)`
  on the proxy node for the test's duration. Without that, the
  system_test tenant has no active interception so dispatch would
  route through `H1PoolForwarder`, which uses a proper chunked decoder
  (`H1ChunkedDecoder`) and is unaffected by this bug.
  """
  use ExUnit.Case, async: false
  require Ash.Query

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  @tenant_id BF.system_test_tenant_id()
  @proxy_node System.get_env("PROXY_NODE", "reactive_proxy@127.0.0.1") |> String.to_atom()
  @system_test_ip {127, 0, 0, 3}

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    # Start distributed Erlang inside setup_all (not at file scope) so it
    # doesn't poison module cache during ExUnit compilation.
    ReactiveProxy.SystemTest.Bootstrap.start_distributed()

    unless Node.alive?() and Node.connect(@proxy_node) do
      raise """
      Test requires distributed Erlang to manipulate the proxy node's
      streaming_h1_via_pool flag. Start the proxy with:

        iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
      """
    end

    # Stash + flip the global streaming_h1_via_pool app env on the proxy
    # node so dispatch routes H1 traffic through ByteFaithfulForward
    # (the code path the bug lives in). Restored in on_exit.
    original_flag =
      :rpc.call(@proxy_node, Application, :get_env, [
        :reactive_proxy,
        :streaming_h1_via_pool,
        :unset
      ])

    :rpc.call(@proxy_node, Application, :put_env, [
      :reactive_proxy,
      :streaming_h1_via_pool,
      false
    ])

    on_exit(fn ->
      case original_flag do
        :unset ->
          :rpc.call(@proxy_node, Application, :delete_env, [
            :reactive_proxy,
            :streaming_h1_via_pool
          ])

        value ->
          :rpc.call(@proxy_node, Application, :put_env, [
            :reactive_proxy,
            :streaming_h1_via_pool,
            value
          ])
      end
    end)

    :ok
  end

  test "BFF chunked: body+terminator in same recv as head — no ghost-502, keep-alive reuse" do
    test_id_1 = "chunked-carryover-1-#{System.unique_integer([:positive])}"
    test_id_2 = "chunked-carryover-2-#{System.unique_integer([:positive])}"

    {upstream_port, upstream_task} = start_chunked_keepalive_upstream(2)

    {:ok, sock} =
      :gen_tcp.connect(
        ~c"127.0.0.1",
        @proxy_port,
        [:binary, active: false, packet: :raw, ip: @system_test_ip],
        5_000
      )

    # Request 1
    t1_start = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.send(sock, build_request(upstream_port, test_id_1))
    {:ok, resp1} = recv_full_response(sock, 5_000)
    t1_elapsed = System.monotonic_time(:millisecond) - t1_start

    # Request 2 on the same inbound connection — exercises keep-alive
    # both at the inbound TCP layer and at the cached upstream socket.
    t2_start = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.send(sock, build_request(upstream_port, test_id_2))
    {:ok, resp2} = recv_full_response(sock, 5_000)
    t2_elapsed = System.monotonic_time(:millisecond) - t2_start

    :gen_tcp.close(sock)
    _ = Task.await(upstream_task, 15_000)

    # --- client-side assertions ---

    assert resp1.status == 200,
           "Request 1 expected 200, got #{resp1.status}. Without the fix, this would be 502 from the ghost-502 path."

    assert resp2.status == 200,
           "Request 2 expected 200, got #{resp2.status}. Without the fix, the first request poisons the connection."

    assert t1_elapsed < 5_000,
           "Request 1 took #{t1_elapsed}ms (expected <5s). The ghost-502 bug waits ~15s for upstream idle timeout."

    assert t2_elapsed < 5_000,
           "Request 2 took #{t2_elapsed}ms (expected <5s)."

    # --- recording assertions ---

    ex1 = wait_for_recording(test_id_1, 5_000)
    ex2 = wait_for_recording(test_id_2, 5_000)

    assert ex1 != nil, "Request 1 exchange not recorded"
    assert ex2 != nil, "Request 2 exchange not recorded"

    assert ex1.status_code == 200, """
    Request 1 recorded as #{ex1.status_code}, expected 200.
    Without the fix, BFF records a phantom 502 even though the client got 200.
    """

    assert ex2.status_code == 200, """
    Request 2 recorded as #{ex2.status_code}, expected 200.
    """

    assert ex1.forwarding_mode == :streaming,
           "Expected forwarding_mode :streaming (BFF path), got #{inspect(ex1.forwarding_mode)}"
  end

  # --- HTTP/1.1 client helpers --------------------------------------------

  defp build_request(upstream_port, test_id) do
    # Absolute-URI proxy request line is how a proxy-aware HTTP client
    # tells us where to forward. Connection: keep-alive ensures the
    # inbound side is reused; the upstream cache hinges on the proxy's
    # internal state being clean between requests.
    "GET http://127.0.0.1:#{upstream_port}/items HTTP/1.1\r\n" <>
      "Host: 127.0.0.1:#{upstream_port}\r\n" <>
      "User-Agent: ChunkedCarryoverProbe/1.0\r\n" <>
      "X-Test-Request-Id: #{test_id}\r\n" <>
      "Connection: keep-alive\r\n" <>
      "Accept: */*\r\n\r\n"
  end

  # Read response head + body. The body is chunked; we read until we see
  # the `0\r\n\r\n` terminator OR timeout.
  defp recv_full_response(sock, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_recv_response(sock, <<>>, deadline)
  end

  defp do_recv_response(sock, acc, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      flunk("Timed out waiting for full response, partial=#{byte_size(acc)} bytes")
    end

    case :gen_tcp.recv(sock, 0, remaining) do
      {:ok, more} ->
        acc = acc <> more

        if String.contains?(acc, "0\r\n\r\n") and String.contains?(acc, "\r\n\r\n") do
          {:ok, parse_response(acc)}
        else
          do_recv_response(sock, acc, deadline)
        end

      {:error, reason} ->
        flunk("recv failed: #{inspect(reason)} (partial: #{byte_size(acc)} bytes)")
    end
  end

  defp parse_response(bytes) do
    [head, _body] = :binary.split(bytes, "\r\n\r\n")
    [status_line | _] = String.split(head, "\r\n")
    [_version, status_str | _] = String.split(status_line, " ", parts: 3)
    status = String.to_integer(status_str)
    %{status: status, raw: bytes}
  end

  # --- upstream that triggers the bug -------------------------------------
  #
  # Sends head + chunked body + `0\r\n\r\n` terminator in a single
  # `:gen_tcp.send` so the proxy reads everything in one recv. This is
  # the exact pattern that triggers the carryover bug: small chunked
  # response that fits in one TCP packet.

  defp start_chunked_keepalive_upstream(n) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        {:active, false},
        {:reuseaddr, true},
        {:ip, {127, 0, 0, 1}},
        {:packet, :raw}
      ])

    {:ok, port} = :inet.port(listen)
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})

        case :gen_tcp.accept(listen, 10_000) do
          {:ok, sock} ->
            handle_n_requests(sock, n)
            Process.sleep(50)
            :gen_tcp.close(sock)

          err ->
            send(parent, {ref, :accept_error, err})
        end

        :gen_tcp.close(listen)
        :ok
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    {port, task}
  end

  defp handle_n_requests(_sock, 0), do: :ok

  defp handle_n_requests(sock, n) do
    case recv_one_h1_request(sock, <<>>, 10_000) do
      {:ok, _bytes, leftover} ->
        body = chunked_body(~s({"item": "ok", "request_remaining": #{n}}))

        response =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: application/json\r\n" <>
            "Transfer-Encoding: chunked\r\n" <>
            "Connection: keep-alive\r\n\r\n" <>
            body

        # ONE write — this is the bug-triggering pattern. The proxy's
        # first recv will pull head + body + terminator together.
        :ok = :gen_tcp.send(sock, response)

        # Stash leftover for the next iteration (pipelined bytes, if any).
        handle_n_requests_with_leftover(sock, n - 1, leftover)

      {:error, _} ->
        :ok
    end
  end

  defp handle_n_requests_with_leftover(sock, 0, _leftover), do: :ok

  defp handle_n_requests_with_leftover(sock, n, leftover) do
    case recv_one_h1_request(sock, leftover, 10_000) do
      {:ok, _bytes, new_leftover} ->
        body = chunked_body(~s({"item": "ok", "request_remaining": #{n}}))

        response =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: application/json\r\n" <>
            "Transfer-Encoding: chunked\r\n" <>
            "Connection: keep-alive\r\n\r\n" <>
            body

        :ok = :gen_tcp.send(sock, response)
        handle_n_requests_with_leftover(sock, n - 1, new_leftover)

      {:error, _} ->
        :ok
    end
  end

  # Build a single-chunk chunked-encoded body: `<hex-size>\r\n<data>\r\n0\r\n\r\n`
  defp chunked_body(data) do
    size_hex = data |> byte_size() |> Integer.to_string(16) |> String.downcase()
    "#{size_hex}\r\n#{data}\r\n0\r\n\r\n"
  end

  defp recv_one_h1_request(sock, acc, timeout) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, _} ->
        head = binary_part(acc, 0, pos + 4)
        leftover = binary_part(acc, pos + 4, byte_size(acc) - pos - 4)
        # GET — no body framing to worry about
        {:ok, head, leftover}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, timeout) do
          {:ok, more} -> recv_one_h1_request(sock, acc <> more, timeout)
          err -> err
        end
    end
  end

  # --- recording lookup ---------------------------------------------------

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
