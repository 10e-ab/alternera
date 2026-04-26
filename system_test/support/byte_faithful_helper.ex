defmodule ReactiveProxy.SystemTest.ByteFaithfulHelper do
  @moduledoc """
  Helpers for byte-faithful HTTP/1.1 system tests (spec 021-implement-a-byte).

  These tests need to verify the exact bytes the proxy sends to the upstream,
  which means using raw `:gen_tcp` listeners as upstreams (TestServer / Plug
  normalize header case and inject defaults).
  """

  @system_test_ip {127, 0, 0, 3}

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
            <<body::binary-size(cl), rest::binary>> = tail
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

        cond do
          not String.contains?(new_acc, "\r\n\r\n") ->
            recv_full_request(sock, new_acc, timeout, expected_body_bytes)

          true ->
            [headers, body] = :binary.split(new_acc, "\r\n\r\n")
            cl = content_length(headers)
            need = max(cl, expected_body_bytes)

            if byte_size(body) >= need do
              new_acc
            else
              recv_full_request(sock, new_acc, timeout, need)
            end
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
  Open a raw TCP connection to the proxy listening on 127.0.0.1:8888,
  bound to the system test tenant IP `127.0.0.3`.
  """
  def connect_proxy(opts \\ []) do
    ip = Keyword.get(opts, :from_ip, @system_test_ip)
    port = Keyword.get(opts, :proxy_port, 8888)
    timeout = Keyword.get(opts, :timeout, 5_000)

    :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, ip: ip], timeout)
  end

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
            <<body::binary-size(cl), rest::binary>> = tail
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
    ip = Keyword.get(opts, :from_ip, @system_test_ip)
    proxy_port = Keyword.get(opts, :proxy_port, 8888)
    timeout = Keyword.get(opts, :timeout, 5_000)

    with {:ok, sock} <-
           :gen_tcp.connect(~c"127.0.0.1", proxy_port, [:binary, active: false, ip: ip], timeout),
         :ok <-
           :gen_tcp.send(
             sock,
             "CONNECT #{target_host}:#{target_port} HTTP/1.1\r\nHost: #{target_host}:#{target_port}\r\n\r\n"
           ),
         {:ok, _connect_response} <- recv_connect_response(sock, timeout),
         {:ok, ssl_sock} <-
           :ssl.connect(sock, [
             {:active, false},
             {:verify, :verify_none},
             {:server_name_indication, String.to_charlist(target_host)},
             {:alpn_advertised_protocols, ["http/1.1"]}
           ]) do
      {:ok, ssl_sock}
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
end
