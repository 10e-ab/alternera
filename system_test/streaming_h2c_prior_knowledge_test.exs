Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingH2cPriorKnowledgeTest do
  @moduledoc """
  Spec § 023-streaming-proxy Acceptance Scenario 4 (T017).

  Cleartext HTTP/2 (h2c prior-knowledge): the client connects to the
  plaintext proxy port and sends the 24-byte HTTP/2 connection preface
  immediately. The proxy MUST detect the preface, open a single
  cleartext H2 upstream connection, and forward streams under the same
  fidelity guarantees as the ALPN-h2 path (Scenario 3).

  Tests:
    - 24-byte preface detection: subsequent SETTINGS exchange succeeds
    - Single GET stream over h2c completes; upstream sees byte-equal
      headers and DATA
    - Multiple multiplexed streams over a single h2c connection

  EXPECTED STATE: RED until T036 (H2PrefaceDetector re-anchor),
  T041 (H2Codec), T043 (Forwarder), T044 (dispatch wiring) land.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  # h2c prior-knowledge inbound has no credential path (see identity-inventory.md);
  # this module's tests speak h2c to the proxy, so they are ip-auth-only.
  @moduletag :requires_ip_auth
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.SystemTestHelper

  @client_ip {127, 0, 0, 3}
  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :auto)
    end)

    :ok
  end

  test "24-byte preface accepted; SETTINGS exchange completes" do
    {upstream_port, server_task} = start_h2c_capture_upstream(1)

    {:ok, conn} =
      Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
        transport_opts: [ip: @client_ip],
        mode: :passive
      )

    # Mint.HTTP2.connect/3 sends the preface + initial SETTINGS as part
    # of connect — if this returns {:ok, conn} the preface was accepted.
    assert conn.__struct__ == Mint.HTTP2,
           "Expected Mint.HTTP2 conn, got: #{inspect(conn.__struct__)}"

    # Now make a request to validate the connection is fully alive.
    # T074: relative `:path` + Host header. `:authority` (= proxy itself)
    # trips the self-loop branch in `Http2Handler.attempt_byte_faithful`,
    # which uses the Host header as the upstream override.
    path = "/h2c"

    headers = [
      {"host", "127.0.0.1:#{upstream_port}"},
      {"x-streaming-h2c", "1"}
    ]

    {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
    {response, conn} = receive_response(conn, ref, 5_000)
    Mint.HTTP2.close(conn)

    assert response.status in 200..299,
           "h2c GET did not complete: status=#{inspect(response.status)}"

    captured = Task.await(server_task, 10_000)

    assert is_list(captured) and captured != [],
           "Upstream did not see any streams: #{inspect(captured)}"

    [first | _] = captured

    assert first.headers[":method"] == "GET", "method lost: #{inspect(first.headers)}"
    assert first.headers["x-streaming-h2c"] == "1", "custom header lost"
  end

  test "multiplexed h2c streams: 3 concurrent GETs on one connection" do
    {upstream_port, server_task} = start_h2c_capture_upstream(3)

    {:ok, conn} =
      Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
        transport_opts: [ip: @client_ip],
        mode: :passive
      )

    {conn, refs} =
      Enum.reduce(1..3, {conn, []}, fn i, {c, acc} ->
        path = "/mux-#{i}"

        headers = [
          {"host", "127.0.0.1:#{upstream_port}"},
          {"x-stream-index", to_string(i)}
        ]

        {:ok, c, ref} = Mint.HTTP2.request(c, "GET", path, headers, nil)
        {c, [ref | acc]}
      end)

    refs = Enum.reverse(refs)

    # Drain all responses (best-effort)
    Enum.each(refs, fn ref ->
      try do
        receive_response(conn, ref, 5_000)
      catch
        _, _ -> :ok
      end
    end)

    Mint.HTTP2.close(conn)

    captured = Task.await(server_task, 15_000)

    assert is_list(captured) and length(captured) == 3,
           "Expected 3 streams at upstream, got #{length(captured)}: #{inspect(captured)}"

    indices =
      captured
      |> Enum.map(& &1.headers["x-stream-index"])
      |> Enum.sort()

    assert indices == ["1", "2", "3"],
           "x-stream-index values lost or mutated: #{inspect(indices)}"
  end

  test "h2c POST: DATA bytes byte-equal at upstream" do
    {upstream_port, server_task} = start_h2c_capture_upstream(1)

    {:ok, conn} =
      Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
        transport_opts: [ip: @client_ip],
        mode: :passive
      )

    body = :crypto.strong_rand_bytes(8192)

    headers = [
      {"host", "127.0.0.1:#{upstream_port}"},
      {"content-length", to_string(byte_size(body))},
      {"x-test-marker", "h2c-data-fidelity"}
    ]

    {:ok, conn, ref} = Mint.HTTP2.request(conn, "POST", "/upload", headers, body)

    _ = receive_response(conn, ref, 5_000)
    Mint.HTTP2.close(conn)

    [stream | _] = Task.await(server_task, 15_000)

    assert stream.data == body,
           "h2c POST DATA byte mismatch — sent_size=#{byte_size(body)} got_size=#{byte_size(stream.data)}"

    assert stream.headers["x-test-marker"] == "h2c-data-fidelity"
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp receive_response(conn, ref, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_recv(conn, ref, deadline, %{status: nil, headers: [], body: []})
  end

  defp do_recv(conn, ref, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      raise "Timeout waiting for response"
    end

    case Mint.HTTP2.recv(conn, 0, remaining) do
      {:ok, conn, responses} ->
        {done, acc} = process_responses(responses, ref, acc)

        if done do
          {finalize(acc), conn}
        else
          do_recv(conn, ref, deadline, acc)
        end

      {:error, _conn, reason, _} ->
        raise "HTTP/2 recv error: #{inspect(reason)}"
    end
  end

  defp process_responses(responses, ref, acc) do
    Enum.reduce(responses, {false, acc}, fn
      {:status, ^ref, status}, {done, acc} -> {done, %{acc | status: status}}
      {:headers, ^ref, headers}, {done, acc} -> {done, %{acc | headers: acc.headers ++ headers}}
      {:data, ^ref, data}, {done, acc} -> {done, %{acc | body: [data | acc.body]}}
      {:done, ^ref}, {_done, acc} -> {true, acc}
      _, x -> x
    end)
  end

  defp finalize(acc) do
    %{
      status: acc.status,
      headers: acc.headers,
      body: acc.body |> Enum.reverse() |> IO.iodata_to_binary()
    }
  end

  # Cleartext h2c capture upstream — accepts a TCP socket, expects the
  # preface, then captures up to `n` streams. See
  # streaming_h2_alpn_fidelity_test.exs for the TLS-h2 sibling.
  defp start_h2c_capture_upstream(n) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})

        case :gen_tcp.accept(listen, 10_000) do
          {:ok, sock} ->
            result =
              try do
                capture_h2c_streams(sock, n)
              rescue
                e -> {:error, {:capture_failed, e}}
              after
                :gen_tcp.close(sock)
                :gen_tcp.close(listen)
              end

            result

          err ->
            :gen_tcp.close(listen)
            err
        end
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    {port, task}
  end

  defp capture_h2c_streams(sock, n) do
    {:ok, preface} = :gen_tcp.recv(sock, 24, 5_000)

    unless preface == @h2_preface do
      raise "bad preface: #{inspect(preface)}"
    end

    # Send empty SETTINGS frame.
    :ok = :gen_tcp.send(sock, <<0::24, 4, 0, 0::32>>)

    decoder = HPAX.new(4096)
    do_capture(sock, n, %{}, decoder, <<>>)
  end

  defp do_capture(_sock, 0, acc, _dec, _buf), do: Map.values(acc)

  defp do_capture(sock, n, acc, decoder, buf) do
    case ensure_frame(sock, buf) do
      {:ok, frame, rest} ->
        case parse_frame(frame) do
          {:headers, sid, end_stream?, header_block} ->
            {:ok, decoded, decoder1} = HPAX.decode(header_block, decoder)
            map = Enum.into(decoded, %{})

            updated =
              Map.update(
                acc,
                sid,
                %{headers: map, data: <<>>},
                fn s -> %{s | headers: Map.merge(s.headers, map)} end
              )

            if end_stream? do
              send_h2c_200(sock, sid)

              if map_size(updated) >= n do
                Map.values(updated)
              else
                do_capture(sock, n, updated, decoder1, rest)
              end
            else
              do_capture(sock, n, updated, decoder1, rest)
            end

          {:data, sid, end_stream?, payload} ->
            updated =
              Map.update(
                acc,
                sid,
                %{headers: %{}, data: payload},
                fn s -> %{s | data: s.data <> payload} end
              )

            if end_stream? do
              send_h2c_200(sock, sid)

              if map_size(updated) >= n do
                Map.values(updated)
              else
                do_capture(sock, n, updated, decoder, rest)
              end
            else
              do_capture(sock, n, updated, decoder, rest)
            end

          :ignore ->
            do_capture(sock, n, acc, decoder, rest)
        end

      {:error, reason} ->
        {:error, {:read_failed, reason, Map.values(acc)}}
    end
  end

  defp ensure_frame(sock, buf) when byte_size(buf) >= 9 do
    <<len::24, _t, _f, _r::1, _s::31, _::binary>> = buf
    needed = 9 + len

    if byte_size(buf) >= needed do
      <<frame::binary-size(^needed), tail::binary>> = buf
      {:ok, frame, tail}
    else
      case :gen_tcp.recv(sock, needed - byte_size(buf), 5_000) do
        {:ok, more} -> ensure_frame(sock, buf <> more)
        err -> err
      end
    end
  end

  defp ensure_frame(sock, buf) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} -> ensure_frame(sock, buf <> data)
      err -> err
    end
  end

  defp parse_frame(<<len::24, type, flags, _r::1, sid::31, payload::binary-size(len)>>) do
    end_stream? = Bitwise.band(flags, 0x1) == 0x1

    case type do
      0x1 -> {:headers, sid, end_stream?, payload}
      0x0 -> {:data, sid, end_stream?, payload}
      _ -> :ignore
    end
  end

  defp send_h2c_200(sock, sid) do
    body = "ok"

    {hb_iodata, _enc} =
      HPAX.encode(:store, [{":status", "200"}, {"content-length", "2"}], HPAX.new(4096))

    # HPAX.encode returns iodata (a list); flatten to binary for framing.
    hb = IO.iodata_to_binary(hb_iodata)
    hdr_frame_len = byte_size(hb)
    # HEADERS with END_HEADERS (0x4)
    hdr_frame = <<hdr_frame_len::24, 1, 0x4, 0::1, sid::31, hb::binary>>
    # DATA with END_STREAM (0x1)
    data_frame = <<byte_size(body)::24, 0, 0x1, 0::1, sid::31, body::binary>>
    :gen_tcp.send(sock, hdr_frame <> data_frame)
  end
end

ExUnit.run()
