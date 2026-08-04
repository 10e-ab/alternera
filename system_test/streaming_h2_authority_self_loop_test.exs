Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingH2AuthoritySelfLoopTest do
  @moduledoc """
  Regression for the h2c self-loop bug where `Mint.HTTP2.connect(:http,
  proxy_host, proxy_port)` produces `:authority = "<proxy_host>:<proxy_port>"`
  on every HEADERS frame. The streaming H2 codec resolved upstream from
  `:authority`, opened a TCP socket to the proxy's own listener, and
  recursed. The fix in `Http2Handler.attempt_byte_faithful/4`
  (`:authority_self_loop` cond arm) detects this — any `:authority` whose
  port matches the proxy's listen port — and falls back to the legacy
  parse-reserialize handler, which uses the `host` request header to
  resolve the real upstream.

  This test exercises that fallback end-to-end:

    1. Starts an h2c mock upstream on a fresh port.
    2. Opens a raw h2c connection to the proxy (`localhost:8888`).
    3. Sends a HEADERS frame whose `:authority` is the proxy itself
       (`localhost:8888`) and whose `host` header points at the mock
       upstream.
    4. Asserts: the proxy returns a successful response, the mock
       upstream received the forwarded request, and no infinite
       recursion / connection storm occurs.

  Without the fallback, the request would loop forever and time out.
  """
  use ExUnit.Case, async: false
  require Logger
  import Bitwise

  @moduletag :system_test
  # h2c prior-knowledge inbound has no credential path (see identity-inventory.md);
  # this module's tests speak h2c to the proxy, so they are ip-auth-only.
  @moduletag :requires_ip_auth
  @moduletag :streaming

  alias ReactiveProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()
  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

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

  test "h2c with :authority pointing at proxy port falls back and forwards via host header" do
    {upstream_port, server_task} = start_h2c_capture_upstream(1)

    {:ok, sock} = BF.connect_proxy()

    response =
      h2c_post(
        sock,
        # CRITICAL: :authority is the PROXY itself (matches proxy_port).
        # Without the self-loop fallback this would recurse.
        authority: "localhost:#{@proxy_port}",
        # Real upstream goes in the host header — the parse-reserialize
        # fallback uses this to find the actual target.
        host_header: "localhost:#{upstream_port}",
        path: "/health",
        body: ""
      )

    :gen_tcp.close(sock)

    assert response.status == 200,
           """
           Expected 200 from proxy, got #{inspect(response.status)} body=#{inspect(response.body)}.
           If the proxy looped back to itself the request would either time out (mint_error)
           or eventually fail with REFUSED_STREAM after hitting the connection limit.
           """

    # The mock upstream should have actually received the request via the
    # host header. If the proxy looped back, it would NOT have reached the
    # mock — the test would fail above with no response or a non-200.
    captured = Task.await(server_task, 8_000)

    assert is_list(captured) and captured != [],
           """
           Mock upstream did not receive any streams — the proxy did not
           forward via the host header. Got: #{inspect(captured)}
           """

    [first | _] = captured

    assert Map.get(first.headers, ":path") == "/health",
           "Expected upstream to receive :path = /health, got: #{inspect(first.headers)}"
  end

  # ------------------------------------------------------------------
  # h2c reverse-proxy client (raw H2 frames over plain TCP)
  # ------------------------------------------------------------------

  defp h2c_post(sock, opts) do
    authority = Keyword.fetch!(opts, :authority)
    host_header = Keyword.fetch!(opts, :host_header)
    path = Keyword.fetch!(opts, :path)
    body = Keyword.fetch!(opts, :body)

    :ok = :gen_tcp.send(sock, @h2_preface)
    :ok = :gen_tcp.send(sock, frame(0x4, 0, 0, <<>>))

    pseudo_headers = [
      {:store, ":method", "GET"},
      {:store, ":scheme", "http"},
      {:store, ":authority", authority},
      {:store, ":path", path},
      {:store, "host", host_header}
    ]

    {hbf, _enc} = HPAX.encode(pseudo_headers, HPAX.new(4096))
    hbf_bin = IO.iodata_to_binary(hbf)

    # HEADERS with END_HEADERS | END_STREAM (no body)
    :ok = :gen_tcp.send(sock, frame(0x1, 0x5, 1, hbf_bin))

    if body != "" do
      :ok = :gen_tcp.send(sock, frame(0x0, 0x1, 1, body))
    end

    drain_response(sock, 8_000)
  end

  defp frame(type, flags, sid, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, sid::31, payload::binary>>
  end

  defp drain_response(sock, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_drain(sock, deadline, <<>>, HPAX.new(4096), %{status: nil, headers: %{}, body: []})
  end

  defp do_drain(sock, deadline, buf, decoder, acc) do
    case ensure_frame(sock, buf, deadline) do
      {:ok, _len, type, flags, sid, payload, rest} ->
        {decoder, acc, done?} = handle_frame(sock, type, flags, sid, payload, decoder, acc)

        if done? do
          finalize_response(acc)
        else
          do_drain(sock, deadline, rest, decoder, acc)
        end

      :timeout ->
        finalize_response(acc)

      :closed ->
        finalize_response(acc)
    end
  end

  defp handle_frame(sock, 0x4, flags, _sid, _payload, decoder, acc) do
    if (flags &&& 0x1) == 0 do
      :gen_tcp.send(sock, frame(0x4, 0x1, 0, <<>>))
    end

    {decoder, acc, false}
  end

  defp handle_frame(_sock, 0x1, flags, sid, payload, decoder, acc) when sid == 1 do
    {:ok, decoded, decoder1} = HPAX.decode(payload, decoder)

    headers_map = Enum.into(decoded, acc.headers, fn {k, v} -> {k, v} end)

    status =
      case List.keyfind(decoded, ":status", 0) do
        {_, v} ->
          case Integer.parse(v) do
            {n, _} -> n
            _ -> acc.status
          end

        _ ->
          acc.status
      end

    end_stream? = (flags &&& 0x1) == 0x1
    {decoder1, %{acc | status: status, headers: headers_map}, end_stream?}
  end

  defp handle_frame(_sock, 0x0, flags, sid, payload, decoder, acc) when sid == 1 do
    end_stream? = (flags &&& 0x1) == 0x1
    {decoder, %{acc | body: [acc.body, payload]}, end_stream?}
  end

  defp handle_frame(_sock, _type, _flags, _sid, _payload, decoder, acc),
    do: {decoder, acc, false}

  defp ensure_frame(sock, buf, deadline) when byte_size(buf) >= 9 do
    <<len::24, type::8, flags::8, _r::1, sid::31, _::binary>> = buf
    needed = 9 + len

    if byte_size(buf) >= needed do
      <<frame_bytes::binary-size(needed), tail::binary>> = buf
      <<_::binary-size(9), payload::binary>> = frame_bytes
      {:ok, len, type, flags, sid, payload, tail}
    else
      read_more(sock, buf, deadline)
    end
  end

  defp ensure_frame(sock, buf, deadline) do
    read_more(sock, buf, deadline)
  end

  defp read_more(sock, buf, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      :timeout
    else
      case :gen_tcp.recv(sock, 0, min(remaining, 500)) do
        {:ok, more} -> ensure_frame(sock, buf <> more, deadline)
        {:error, :timeout} -> :timeout
        {:error, _} -> :closed
      end
    end
  end

  defp finalize_response(acc) do
    %{
      status: acc.status,
      headers: acc.headers,
      body: IO.iodata_to_binary(acc.body)
    }
  end

  # ------------------------------------------------------------------
  # h2c capture upstream (minimal H2 server)
  # ------------------------------------------------------------------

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
          {:ok, server_sock} ->
            try do
              capture_h2c_streams(server_sock, n)
            rescue
              e -> {:error, {:capture_failed, e}}
            after
              :gen_tcp.close(server_sock)
              :gen_tcp.close(listen)
            end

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

    :ok = :gen_tcp.send(sock, frame(0x4, 0, 0, <<>>))

    decoder = HPAX.new(4096)
    do_capture(sock, n, %{}, decoder, <<>>)
  end

  defp do_capture(_sock, 0, acc, _dec, _buf), do: Map.values(acc)

  defp do_capture(sock, n, acc, decoder, buf) do
    case capture_ensure_frame(sock, buf) do
      {:ok, frame_bytes, rest} ->
        case parse_capture_frame(frame_bytes) do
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
              send_capture_200(sock, sid)

              if map_size(updated) >= n do
                Map.values(updated)
              else
                do_capture(sock, n - 1, updated, decoder1, rest)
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
              send_capture_200(sock, sid)

              if map_size(updated) >= n do
                Map.values(updated)
              else
                do_capture(sock, n - 1, updated, decoder, rest)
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

  defp capture_ensure_frame(sock, buf) when byte_size(buf) >= 9 do
    <<len::24, _t, _f, _r::1, _s::31, _::binary>> = buf
    needed = 9 + len

    if byte_size(buf) >= needed do
      <<frame_bytes::binary-size(needed), tail::binary>> = buf
      {:ok, frame_bytes, tail}
    else
      case :gen_tcp.recv(sock, needed - byte_size(buf), 5_000) do
        {:ok, more} -> capture_ensure_frame(sock, buf <> more)
        err -> err
      end
    end
  end

  defp capture_ensure_frame(sock, buf) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} -> capture_ensure_frame(sock, buf <> data)
      err -> err
    end
  end

  defp parse_capture_frame(<<len::24, type, flags, _r::1, sid::31, payload::binary-size(len)>>) do
    end_stream? = (flags &&& 0x1) == 0x1

    case type do
      0x1 -> {:headers, sid, end_stream?, payload}
      0x0 -> {:data, sid, end_stream?, payload}
      _ -> :ignore
    end
  end

  defp send_capture_200(sock, sid) do
    body = ~s({"upstream":"ok"})

    {hb, _enc} =
      HPAX.encode(
        [
          {:store, ":status", "200"},
          {:store, "content-type", "application/json"},
          {:store, "content-length", to_string(byte_size(body))}
        ],
        HPAX.new(4096)
      )

    hb_bin = IO.iodata_to_binary(hb)

    hdr_frame = frame(0x1, 0x4, sid, hb_bin)
    data_frame = frame(0x0, 0x1, sid, body)
    :gen_tcp.send(sock, hdr_frame <> data_frame)
  end
end

ExUnit.run()
