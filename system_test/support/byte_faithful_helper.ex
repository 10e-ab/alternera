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
end
