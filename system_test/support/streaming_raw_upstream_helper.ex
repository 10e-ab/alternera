# Test files `Code.require_file` this helper directly, often before the
# bootstrap has loaded the identity modules it calls into. Requiring them
# here keeps the compile order independent of the caller (require_file is
# idempotent, so the bootstrap's own require of the same path is a no-op).
Code.require_file(Path.join(__DIR__, "test_identity.ex"))

defmodule AlterneraProxy.SystemTest.StreamingRawUpstreamHelper do
  @moduledoc """
  Helpers for byte-fidelity streaming system tests (originally spec
  021-implement-a-byte; the byte-faithful guarantee is now served by the
  streaming forwarding path).

  These tests need to verify the exact bytes the proxy sends to the upstream,
  which means using raw `:gen_tcp` listeners as upstreams (TestServer / Plug
  normalize header case and inject defaults).
  """

  alias AlterneraProxy.SystemTest.TestIdentity

  @doc """
  The identity-mode proxy-authorization line for hand-written request heads:
  `"proxy-authorization: …\\r\\n"` in basic mode, `""` in ip mode.
  """
  def proxy_auth_line(slot \\ :primary), do: TestIdentity.proxy_auth_line(slot)

  # Identity-aware source bind: [ip: tuple] in ip mode, [] in basic mode.
  defp bind_opts(nil), do: []
  defp bind_opts(ip), do: [ip: ip]

  @doc """
  Start a raw TCP upstream listener that captures the exact bytes received
  for one accepted connection and replies with `200 OK` (or a caller-supplied
  response).

  Returns `{port, task}` — `task` resolves to the captured bytes when the
  client closes (or after Content-Length has been received).
  """
  def start_capture_upstream(opts \\ []) do
    response = Keyword.get(opts, :response, default_200())
    body_bytes = Keyword.get(opts, :body_bytes, 0)
    expect_close = Keyword.get(opts, :expect_close, false)
    accept_timeout = Keyword.get(opts, :accept_timeout, 10_000)
    recv_timeout = Keyword.get(opts, :recv_timeout, 10_000)

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})

        case :gen_tcp.accept(listen, accept_timeout) do
          {:ok, sock} ->
            data =
              if expect_close do
                recv_until_close(sock, <<>>, recv_timeout)
              else
                recv_full_request(sock, <<>>, recv_timeout, body_bytes)
              end

            _ = :gen_tcp.send(sock, response)
            # Brief pause to let the proxy drain the response.
            Process.sleep(50)
            :gen_tcp.close(sock)
            :gen_tcp.close(listen)
            data

          {:error, reason} ->
            :gen_tcp.close(listen)
            {:error, reason}
        end
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    {port, task}
  end

  @doc """
  Start a raw TCP upstream that handles `n` sequential requests on the same
  accepted connection (HTTP/1.1 keep-alive). Returns `{port, task}`. The task
  resolves to a list of `n` request byte buffers in order.
  """
  def start_keepalive_upstream(n, opts \\ []) do
    accept_timeout = Keyword.get(opts, :accept_timeout, 10_000)
    recv_timeout = Keyword.get(opts, :recv_timeout, 10_000)

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})
        {:ok, sock} = :gen_tcp.accept(listen, accept_timeout)

        result = read_n_requests(sock, n, [], <<>>, recv_timeout)

        # Pause briefly before close so client can drain the last response.
        Process.sleep(50)
        :gen_tcp.close(sock)
        :gen_tcp.close(listen)
        result
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    {port, task}
  end

  defp read_n_requests(_sock, 0, acc, _carry, _timeout), do: Enum.reverse(acc)

  defp read_n_requests(sock, n, acc, carry, timeout) do
    case extract_one_request(sock, carry, timeout) do
      {:ok, request_bytes, leftover} ->
        body = "OK"
        response =
          "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <> body

        :ok = :gen_tcp.send(sock, response)
        read_n_requests(sock, n - 1, [request_bytes | acc], leftover, timeout)

      {:error, _reason} ->
        Enum.reverse(acc)
    end
  end

  defp extract_one_request(sock, carry, timeout) do
    case ensure_headers(sock, carry, timeout) do
      {:ok, full} ->
        [head, tail] = :binary.split(full, "\r\n\r\n")
        cl = content_length(head)

        cond do
          cl == 0 ->
            {:ok, head <> "\r\n\r\n", tail}

          byte_size(tail) >= cl ->
            <<body::binary-size(^cl), rest::binary>> = tail
            {:ok, head <> "\r\n\r\n" <> body, rest}

          true ->
            need = cl - byte_size(tail)
            case :gen_tcp.recv(sock, need, timeout) do
              {:ok, more} ->
                {:ok, head <> "\r\n\r\n" <> tail <> more, <<>>}

              other ->
                other
            end
        end

      other ->
        other
    end
  end

  defp ensure_headers(sock, acc, timeout) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, timeout) do
        {:ok, data} -> ensure_headers(sock, acc <> data, timeout)
        other -> other
      end
    end
  end

  defp content_length(headers) do
    headers
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [name, value] ->
          if String.downcase(String.trim(name)) == "content-length" do
            value |> String.trim() |> String.to_integer()
          else
            nil
          end

        _ ->
          nil
      end
    end)
  end

  defp recv_full_request(sock, acc, timeout, expected_body_bytes) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} ->
        new_acc = acc <> data

        if String.contains?(new_acc, "\r\n\r\n") do
          [headers, body] = :binary.split(new_acc, "\r\n\r\n")
          cl = content_length(headers)
          need = max(cl, expected_body_bytes)

          if byte_size(body) >= need do
            new_acc
          else
            recv_full_request(sock, new_acc, timeout, need)
          end
        else
          recv_full_request(sock, new_acc, timeout, expected_body_bytes)
        end

      {:error, :closed} ->
        acc

      {:error, _} ->
        acc
    end
  end

  defp recv_until_close(sock, acc, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} -> recv_until_close(sock, acc <> data, timeout)
      {:error, :closed} -> acc
      {:error, _} -> acc
    end
  end

  @doc """
  Open a raw TCP connection to the proxy listening on 127.0.0.1:8888.
  In ip identity mode the socket binds the system-test tenant IP `127.0.0.3`;
  in basic mode there is no source bind (callers add `proxy_auth_line/1`
  to their hand-written request heads instead).
  """
  def connect_proxy(opts \\ []) do
    ip = Keyword.get(opts, :from_ip, TestIdentity.client_ip(:primary))
    port = Keyword.get(opts, :proxy_port, String.to_integer(System.get_env("PROXY_PORT", "8888")))
    timeout = Keyword.get(opts, :timeout, 5_000)

    :gen_tcp.connect(proxy_host_charlist(), port, [:binary, active: false] ++ bind_opts(ip), timeout)
  end

  defp proxy_host_charlist, do: String.to_charlist(System.get_env("PROXY_HOST", "127.0.0.1"))

  @doc """
  Receive bytes from a socket until either close, timeout, or N bytes received.
  Returns the accumulated binary.
  """
  def recv_response(sock, timeout) do
    do_recv_response(sock, <<>>, timeout)
  end

  defp do_recv_response(sock, acc, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} -> do_recv_response(sock, acc <> data, timeout)
      {:error, :closed} -> acc
      {:error, :timeout} -> acc
      {:error, _} -> acc
    end
  end

  defp default_200 do
    body = "OK"
    "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
  end

  @doc "Returns the system test tenant ID (127.0.0.3 → b2512db0-...)."
  def system_test_tenant_id, do: "b2512db0-3bef-42ec-a13f-02925c297063"

  @doc """
  Start a raw TLS upstream listener that captures the exact application-layer
  bytes received for one accepted connection and replies with `200 OK` (or a
  caller-supplied response). The cert is a freshly-generated self-signed EC
  certificate; the system test tenant must have `localhost` (or `127.0.0.1`,
  per `cn`) in `ssl_skip_verification_hostnames` for the proxy to accept it.

  Returns `{port, task}` — `task` resolves to the captured bytes.

  Used to verify FR-019b (byte-faithful forwarding over upstream TLS) and
  FR-019f (the original Caddy case-sensitive matcher works over HTTPS).
  """
  def start_tls_capture_upstream(opts \\ []) do
    response = Keyword.get(opts, :response, default_200())
    body_bytes = Keyword.get(opts, :body_bytes, 0)
    expect_close = Keyword.get(opts, :expect_close, false)
    accept_timeout = Keyword.get(opts, :accept_timeout, 10_000)
    recv_timeout = Keyword.get(opts, :recv_timeout, 10_000)
    cn = Keyword.get(opts, :cn, "localhost")

    {cert_der, key_entry} = self_signed_cert(cn)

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

        with {:ok, sock} <- :ssl.transport_accept(listen, accept_timeout),
             {:ok, ssl_sock} <- :ssl.handshake(sock, [], 5_000) do
          data =
            if expect_close do
              tls_recv_until_close(ssl_sock, <<>>, recv_timeout)
            else
              tls_recv_full_request(ssl_sock, <<>>, recv_timeout, body_bytes)
            end

          _ = :ssl.send(ssl_sock, response)
          Process.sleep(50)
          :ssl.close(ssl_sock)
          :ssl.close(listen)
          data
        else
          err ->
            :ssl.close(listen)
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

  @doc """
  Start a raw TLS upstream that handles `n` sequential requests on the same
  accepted TLS connection. Returns `{port, task}`. The task resolves to a list
  of `n` decrypted-request byte buffers in order.

  Used to verify FR-010 over HTTPS: 1:1 inbound→upstream TLS connection
  reuse across multiple requests inside a single CONNECT-MITM tunnel.
  """
  def start_tls_keepalive_upstream(n, opts \\ []) do
    accept_timeout = Keyword.get(opts, :accept_timeout, 10_000)
    recv_timeout = Keyword.get(opts, :recv_timeout, 10_000)
    cn = Keyword.get(opts, :cn, "localhost")

    {cert_der, key_entry} = self_signed_cert(cn)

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

        with {:ok, sock} <- :ssl.transport_accept(listen, accept_timeout),
             {:ok, ssl_sock} <- :ssl.handshake(sock, [], 5_000) do
          result = tls_read_n_requests(ssl_sock, n, [], <<>>, recv_timeout)

          Process.sleep(50)
          :ssl.close(ssl_sock)
          :ssl.close(listen)
          result
        else
          err ->
            :ssl.close(listen)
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

  defp tls_read_n_requests(_sock, 0, acc, _carry, _timeout), do: Enum.reverse(acc)

  defp tls_read_n_requests(sock, n, acc, carry, timeout) do
    case tls_extract_one_request(sock, carry, timeout) do
      {:ok, request_bytes, leftover} ->
        body = "OK"
        response =
          "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <> body

        :ok = :ssl.send(sock, response)
        tls_read_n_requests(sock, n - 1, [request_bytes | acc], leftover, timeout)

      {:error, _reason} ->
        Enum.reverse(acc)
    end
  end

  defp tls_extract_one_request(sock, carry, timeout) do
    case tls_ensure_headers(sock, carry, timeout) do
      {:ok, full} ->
        [head, tail] = :binary.split(full, "\r\n\r\n")
        cl = content_length(head)

        cond do
          cl == 0 ->
            {:ok, head <> "\r\n\r\n", tail}

          byte_size(tail) >= cl ->
            <<body::binary-size(^cl), rest::binary>> = tail
            {:ok, head <> "\r\n\r\n" <> body, rest}

          true ->
            need = cl - byte_size(tail)

            case :ssl.recv(sock, need, timeout) do
              {:ok, more} ->
                {:ok, head <> "\r\n\r\n" <> tail <> more, <<>>}

              other ->
                other
            end
        end

      other ->
        other
    end
  end

  defp tls_ensure_headers(sock, acc, timeout) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :ssl.recv(sock, 0, timeout) do
        {:ok, data} -> tls_ensure_headers(sock, acc <> data, timeout)
        other -> other
      end
    end
  end

  defp tls_recv_full_request(sock, acc, timeout, body_bytes) do
    case :ssl.recv(sock, 0, timeout) do
      {:ok, data} ->
        new_acc = acc <> data

        case :binary.match(new_acc, "\r\n\r\n") do
          :nomatch ->
            tls_recv_full_request(sock, new_acc, timeout, body_bytes)

          {head_end, _} ->
            head_size = head_end + 4
            received_body = byte_size(new_acc) - head_size
            need = max(body_bytes - received_body, 0)

            if need == 0 do
              new_acc
            else
              tls_recv_full_request(sock, new_acc, timeout, body_bytes)
            end
        end

      {:error, :closed} ->
        acc

      {:error, _} ->
        acc
    end
  end

  defp tls_recv_until_close(sock, acc, timeout) do
    case :ssl.recv(sock, 0, timeout) do
      {:ok, data} -> tls_recv_until_close(sock, acc <> data, timeout)
      {:error, :closed} -> acc
      {:error, _} -> acc
    end
  end

  @doc """
  Open an HTTPS-via-CONNECT-MITM tunnel through the proxy. Returns
  `{:ok, ssl_socket}` once the proxy has minted a cert and completed the inner
  TLS handshake with us as the TLS client (with `verify: :verify_none`, since
  the proxy mints a CA-signed cert that the test client doesn't trust). After
  the handshake, raw HTTP/1.1 bytes can be `:ssl.send`ed and the proxy will
  forward them byte-faithful into the upstream TLS tunnel.
  """
  def connect_https_proxy(target_host, target_port, opts \\ []) do
    ip = Keyword.get(opts, :from_ip, TestIdentity.client_ip(:primary))
    proxy_port = Keyword.get(opts, :proxy_port, String.to_integer(System.get_env("PROXY_PORT", "8888")))
    timeout = Keyword.get(opts, :timeout, 5_000)
    alpn = Keyword.get(opts, :alpn, ["http/1.1"])

    with {:ok, sock} <-
           :gen_tcp.connect(
             proxy_host_charlist(),
             proxy_port,
             [:binary, active: false] ++ bind_opts(ip),
             timeout
           ),
         :ok <-
           :gen_tcp.send(
             sock,
             "CONNECT #{target_host}:#{target_port} HTTP/1.1\r\nHost: #{target_host}:#{target_port}\r\n" <>
               TestIdentity.proxy_auth_line(:primary) <> "\r\n"
           ),
         {:ok, _connect_response} <- recv_connect_response(sock, timeout) do
      :ssl.connect(sock, [
        {:active, false},
        {:verify, :verify_none},
        {:server_name_indication, String.to_charlist(target_host)},
        {:alpn_advertised_protocols, alpn}
      ])
    end
  end

  defp recv_connect_response(sock, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} ->
        if String.contains?(data, "\r\n\r\n") do
          {:ok, data}
        else
          # Wait for full status line + headers + blank line
          case :gen_tcp.recv(sock, 0, timeout) do
            {:ok, more} -> {:ok, data <> more}
            err -> err
          end
        end

      err ->
        err
    end
  end

  @doc """
  Receive bytes from a TLS socket until close, timeout, or no more data.
  """
  def recv_tls_response(sock, timeout) do
    do_recv_tls(sock, <<>>, timeout)
  end

  defp do_recv_tls(sock, acc, timeout) do
    case :ssl.recv(sock, 0, timeout) do
      {:ok, data} -> do_recv_tls(sock, acc <> data, timeout)
      {:error, :closed} -> acc
      {:error, :timeout} -> acc
      {:error, _} -> acc
    end
  end

  defp self_signed_cert(cn) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=#{cn}", validity: 365)
    {X509.Certificate.to_der(cert), {:ECPrivateKey, X509.PrivateKey.to_der(key)}}
  end

  # ============================================================
  # WebSocket-over-TLS upstream + client (T067 / Phase 3.9)
  # ============================================================
  #
  # The byte-faithful WebSocket relay must work identically inside a
  # CONNECT-MITM TLS tunnel (FR-019a generalised to the post-upgrade
  # frame stream). These helpers are minimal: text + binary + ping/pong
  # + close are enough to drive the relay through every code path it
  # needs. Permessage-deflate is covered by the plaintext T066 test;
  # compression is transport-agnostic so layering it on TLS adds no
  # additional relay-level coverage.

  @ws_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  @doc """
  Start a TLS-terminated WebSocket echo upstream. Accepts one connection,
  performs the handshake (computes `Sec-WebSocket-Accept` from the client
  key), then echoes every text/binary frame and replies to pings with a
  pong of the same payload. Closes when it sees a client close frame.

  Returns `{port, task}`. The task resolves to `:ok` when the session
  ends, or `{:error, reason}` on failure. Useful when the test only
  needs the round-trip behaviour, not visibility into raw frame bytes.

  ## Options

    * `:close_after_messages` — after this many data frames echoed, the
      server initiates a clean close handshake (used by T068 case b).
    * `:abrupt_close_after_messages` — after this many data frames
      echoed, the server abruptly closes the underlying socket without
      a WebSocket close frame (used by T068 case c — emulates RST/abend).
  """
  def start_tls_ws_echo_upstream(opts \\ []) do
    accept_timeout = Keyword.get(opts, :accept_timeout, 10_000)
    recv_timeout = Keyword.get(opts, :recv_timeout, 10_000)
    cn = Keyword.get(opts, :cn, "localhost")
    loop_opts = Keyword.take(opts, [:close_after_messages, :abrupt_close_after_messages])

    {cert_der, key_entry} = self_signed_cert(cn)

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

        with {:ok, raw} <- :ssl.transport_accept(listen, accept_timeout),
             {:ok, sock} <- :ssl.handshake(raw, [], 5_000),
             {:ok, ws_key, leftover} <- read_ws_handshake(sock, <<>>, recv_timeout),
             :ok <- send_ws_101(sock, ws_key) do
          result = ws_echo_loop(sock, leftover, recv_timeout, loop_opts)
          # Brief pause so the relay drains in-flight bytes.
          Process.sleep(50)
          :ssl.close(sock)
          :ssl.close(listen)
          result
        else
          err ->
            :ssl.close(listen)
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

  defp read_ws_handshake(sock, acc, timeout) do
    case :binary.match(acc, "\r\n\r\n") do
      {hdr_end, _} ->
        head_size = hdr_end + 4
        <<head::binary-size(^head_size), leftover::binary>> = acc

        case extract_header(head, "sec-websocket-key") do
          nil -> {:error, :missing_ws_key}
          key -> {:ok, key, leftover}
        end

      :nomatch ->
        case :ssl.recv(sock, 0, timeout) do
          {:ok, data} -> read_ws_handshake(sock, acc <> data, timeout)
          err -> err
        end
    end
  end

  defp extract_header(head, name) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == name, do: String.trim(v), else: nil

        _ ->
          nil
      end
    end)
  end

  defp send_ws_101(sock, ws_key) do
    accept = :crypto.hash(:sha, ws_key <> @ws_guid) |> Base.encode64()

    response =
      "HTTP/1.1 101 Switching Protocols\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Accept: #{accept}\r\n" <>
        "\r\n"

    :ssl.send(sock, response)
  end

  defp ws_echo_loop(sock, buffer, timeout, opts) do
    close_after = Keyword.get(opts, :close_after_messages, :infinity)
    abrupt_close_after = Keyword.get(opts, :abrupt_close_after_messages, :infinity)
    seen = Keyword.get(opts, :_seen, 0)

    cond do
      is_integer(close_after) and seen >= close_after ->
        # Server initiates the close handshake.
        _ = :ssl.send(sock, encode_server_frame(0x8, <<1000::16, "server-bye"::binary>>))
        # Wait for client's close echo, then return.
        _ = :ssl.recv(sock, 0, 2_000)
        :ok

      is_integer(abrupt_close_after) and seen >= abrupt_close_after ->
        ws_abrupt_close(sock)

      true ->
        ws_echo_process_buffer(sock, buffer, timeout, opts, seen)
    end
  end

  # Hard reset — close the socket without TLS close_notify or TCP FIN.
  # `:ssl.close/1` does send close_notify; for a true RST we'd need
  # SO_LINGER=0 at the underlying TCP level. Emulate via setopts on
  # the wrapped socket.
  defp ws_abrupt_close(sock) do
    case :ssl.getopts(sock, [:active]) do
      {:ok, _} -> :ssl.setopts(sock, [{:linger, {true, 0}}])
      _ -> :ok
    end

    :ssl.close(sock)
    :ok
  end

  defp ws_echo_process_buffer(sock, buffer, timeout, opts, seen) do
    case parse_one_frame(buffer) do
      {:ok, opcode, payload, rest} ->
        case handle_echo_frame(sock, opcode, payload) do
          :continue ->
            bumped = if opcode in [0x1, 0x2], do: seen + 1, else: seen
            ws_echo_loop(sock, rest, timeout, Keyword.put(opts, :_seen, bumped))

          :stop ->
            :ok
        end

      :need_more ->
        case :ssl.recv(sock, 0, timeout) do
          {:ok, more} -> ws_echo_loop(sock, buffer <> more, timeout, opts)
          {:error, :closed} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp handle_echo_frame(sock, opcode, payload) when opcode in [0x1, 0x2] do
    # Echo data frames back as a server frame (FIN=1, no mask).
    frame = encode_server_frame(opcode, payload)
    case :ssl.send(sock, frame) do
      :ok -> :continue
      _ -> :stop
    end
  end

  defp handle_echo_frame(sock, 0x9, payload) do
    # ping → pong
    frame = encode_server_frame(0xA, payload)
    case :ssl.send(sock, frame) do
      :ok -> :continue
      _ -> :stop
    end
  end

  defp handle_echo_frame(sock, 0x8, payload) do
    # close → echo close, then stop
    frame = encode_server_frame(0x8, payload)
    _ = :ssl.send(sock, frame)
    :stop
  end

  defp handle_echo_frame(_sock, _other, _payload), do: :continue

  # Returns {:ok, opcode, unmasked_payload, rest} | :need_more | {:error, _}
  defp parse_one_frame(<<_fin::1, _rsv::3, opcode::4, mask_bit::1, len::7, rest::binary>> = all) do
    cond do
      len == 126 ->
        case rest do
          <<ext_len::16, after_len::binary>> ->
            parse_frame_payload(opcode, mask_bit, ext_len, after_len, all)

          _ ->
            :need_more
        end

      len == 127 ->
        case rest do
          <<ext_len::64, after_len::binary>> ->
            parse_frame_payload(opcode, mask_bit, ext_len, after_len, all)

          _ ->
            :need_more
        end

      true ->
        parse_frame_payload(opcode, mask_bit, len, rest, all)
    end
  end

  defp parse_one_frame(_), do: :need_more

  defp parse_frame_payload(opcode, mask_bit, len, after_len, _all) do
    if mask_bit == 1 do
      case after_len do
        <<mask::binary-size(4), payload_and_rest::binary>> when byte_size(payload_and_rest) >= len ->
          <<masked::binary-size(^len), rest::binary>> = payload_and_rest
          {:ok, opcode, ws_unmask(masked, mask), rest}

        _ ->
          :need_more
      end
    else
      case after_len do
        <<payload::binary-size(^len), rest::binary>> when byte_size(after_len) >= len ->
          {:ok, opcode, payload, rest}

        _ ->
          :need_more
      end
    end
  end

  defp ws_unmask(data, <<m1, m2, m3, m4>>) do
    do_unmask(data, {m1, m2, m3, m4}, 0, [])
  end

  defp do_unmask(<<>>, _mask, _i, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp do_unmask(<<b, rest::binary>>, {m1, m2, m3, m4} = mask, i, acc) do
    m =
      case rem(i, 4) do
        0 -> m1
        1 -> m2
        2 -> m3
        3 -> m4
      end

    do_unmask(rest, mask, i + 1, [Bitwise.bxor(b, m) | acc])
  end

  defp encode_server_frame(opcode, payload) do
    len = byte_size(payload)
    fin_op = Bitwise.bor(0x80, Bitwise.band(opcode, 0x0F))

    length_bytes =
      cond do
        len < 126 -> <<0::1, len::7>>
        len < 65_536 -> <<0::1, 126::7, len::16>>
        true -> <<0::1, 127::7, len::64>>
      end

    <<fin_op>> <> length_bytes <> payload
  end

  @doc """
  Open an HTTPS-via-CONNECT-MITM tunnel and complete a WebSocket upgrade
  to `path` against `target_host:target_port`. Returns
  `{:ok, %{socket: ssl_sock, ws_key: key}}` after the proxy and upstream
  have both produced a `101 Switching Protocols`. The returned `:ssl`
  socket is then ready for raw WebSocket frame I/O via `ws_send_*` /
  `ws_recv_frame`.
  """
  def open_https_ws_session(target_host, target_port, path \\ "/", opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    extra_headers = Keyword.get(opts, :headers, [])

    with {:ok, ssl_sock} <- connect_https_proxy(target_host, target_port, opts) do
      key = :crypto.strong_rand_bytes(16) |> Base.encode64()

      extra_lines = Enum.map_join(extra_headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

      request =
        "GET #{path} HTTP/1.1\r\n" <>
          "Host: #{target_host}:#{target_port}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n" <>
          extra_lines <>
          "\r\n"

      with :ok <- :ssl.send(ssl_sock, request),
           {:ok, response, leftover} <- recv_ws_upgrade_response(ssl_sock, <<>>, timeout) do
        if response =~ "101" do
          {:ok, %{socket: ssl_sock, ws_key: key, buffer: leftover}}
        else
          :ssl.close(ssl_sock)
          {:error, {:upgrade_failed, response}}
        end
      end
    end
  end

  defp recv_ws_upgrade_response(sock, acc, timeout) do
    case :binary.match(acc, "\r\n\r\n") do
      {hdr_end, _} ->
        head_size = hdr_end + 4
        <<head::binary-size(^head_size), leftover::binary>> = acc
        {:ok, head, leftover}

      :nomatch ->
        case :ssl.recv(sock, 0, timeout) do
          {:ok, data} -> recv_ws_upgrade_response(sock, acc <> data, timeout)
          err -> err
        end
    end
  end

  @doc "Send a masked client text frame on a TLS WS session."
  def ws_send_text(%{socket: sock}, text), do: :ssl.send(sock, encode_client_frame(0x1, text))

  @doc "Send a masked client binary frame on a TLS WS session."
  def ws_send_binary(%{socket: sock}, data), do: :ssl.send(sock, encode_client_frame(0x2, data))

  @doc "Send a masked client ping frame on a TLS WS session."
  def ws_send_ping(%{socket: sock}, data \\ <<>>),
    do: :ssl.send(sock, encode_client_frame(0x9, data))

  @doc "Send a masked client close frame on a TLS WS session."
  def ws_send_close(%{socket: sock}, code, reason) do
    payload =
      cond do
        is_integer(code) and is_binary(reason) -> <<code::16, reason::binary>>
        is_integer(code) -> <<code::16>>
        true -> <<>>
      end

    :ssl.send(sock, encode_client_frame(0x8, payload))
  end

  @doc """
  Receive one WebSocket frame from a TLS WS session. Returns
  `{:ok, opcode, payload, session}`. Buffers any leftover bytes on the
  session map for the next call.
  """
  def ws_recv_frame(%{socket: sock, buffer: buf} = session, timeout \\ 5_000) do
    case parse_one_frame(buf) do
      {:ok, opcode, payload, rest} ->
        {:ok, opcode, payload, %{session | buffer: rest}}

      :need_more ->
        case :ssl.recv(sock, 0, timeout) do
          {:ok, data} -> ws_recv_frame(%{session | buffer: buf <> data}, timeout)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc "Close a TLS WS session's underlying socket."
  def ws_close_session(%{socket: sock}), do: :ssl.close(sock)

  defp encode_client_frame(opcode, payload) do
    len = byte_size(payload)
    mask_key = :crypto.strong_rand_bytes(4)
    masked = ws_unmask(payload, mask_key)
    fin_op = Bitwise.bor(0x80, Bitwise.band(opcode, 0x0F))

    length_bytes =
      cond do
        len < 126 -> <<1::1, len::7>>
        len < 65_536 -> <<1::1, 126::7, len::16>>
        true -> <<1::1, 127::7, len::64>>
      end

    <<fin_op>> <> length_bytes <> mask_key <> masked
  end
end
