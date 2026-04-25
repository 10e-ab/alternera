defmodule ReactiveProxy.Proxy.Http1BodyTee do
  @moduledoc """
  Streams an HTTP/1.1 request body from `from_socket` to `to_socket` byte-for-
  byte while capturing an inspection view to memory, file, or `:discard`.

  See `specs/021-implement-a-byte/contracts/internal-modules.md` § Http1BodyTee.

  Backpressure: the loop is synchronous read → send → capture, so a slow
  upstream automatically pauses inbound reads. No internal buffering beyond
  one chunk.

  Recv from socket is performed via `recv/3`; for tests the socket can be a
  `{:mock, pid}` tuple where `pid` accepts a `{:recv, len, timeout}` and a
  `{:send, data}` `GenServer.call/2`.
  """

  @recv_timeout 30_000
  @recv_chunk 16_384

  @type framing :: {:length, non_neg_integer} | :chunked | :no_body
  @type capture_target ::
          {:memory, non_neg_integer}
          | {:file, Path.t()}
          | :discard

  @spec stream(socket :: any, socket :: any, framing, capture_target, keyword) ::
          {:ok, binary | Path.t() | nil} | {:error, term}
  def stream(_from, _to, :no_body, _capture, _opts), do: {:ok, nil}

  def stream(from, to, framing, capture, _opts) do
    cap = init_capture(capture)

    result =
      case framing do
        {:length, n} -> stream_length(from, to, n, cap)
        :chunked -> stream_chunked(from, to, cap)
      end

    finalize_capture(result, cap)
  end

  # --- length-framed ---

  defp stream_length(_from, _to, 0, cap), do: {:ok, cap}

  defp stream_length(from, to, remaining, cap) do
    want = min(remaining, @recv_chunk)

    case do_recv(from, want) do
      {:ok, bytes} ->
        case do_send(to, bytes) do
          :ok ->
            cap = capture_bytes(cap, bytes)
            stream_length(from, to, remaining - byte_size(bytes), cap)

          {:error, reason} ->
            {:error, {:upstream_send_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:inbound_recv_failed, reason}}
    end
  end

  # --- chunked ---

  defp stream_chunked(from, to, cap) do
    case read_chunk_size_line(from, <<>>) do
      {:ok, line, size} ->
        case do_send(to, line) do
          :ok ->
            cap = capture_bytes(cap, line)

            if size == 0 do
              # read trailers up to terminating empty CRLF line
              read_until_empty_line(from, to, cap)
            else
              # read `size` bytes + trailing CRLF
              case copy_n(from, to, size, cap) do
                {:ok, cap} ->
                  case copy_n(from, to, 2, cap) do
                    {:ok, cap} -> stream_chunked(from, to, cap)
                    err -> err
                  end

                err ->
                  err
              end
            end

          {:error, reason} ->
            {:error, {:upstream_send_failed, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_chunk_size_line(from, acc) do
    case do_recv(from, 1) do
      {:ok, <<c>>} ->
        acc = acc <> <<c>>

        if has_crlf?(acc) do
          line = acc
          [size_part | _ext] = String.split(String.trim_trailing(line, "\r\n"), ";", parts: 2)

          case Integer.parse(size_part, 16) do
            {n, _} -> {:ok, line, n}
            :error -> {:error, :invalid_chunk_size}
          end
        else
          read_chunk_size_line(from, acc)
        end

      err ->
        err
    end
  end

  defp has_crlf?(bin) do
    bs = byte_size(bin)
    bs >= 2 and binary_part(bin, bs - 2, 2) == "\r\n"
  end

  defp read_until_empty_line(from, to, cap) do
    case read_until_crlf(from, <<>>) do
      {:ok, "\r\n" = line} ->
        case do_send(to, line) do
          :ok -> {:ok, capture_bytes(cap, line)}
          {:error, reason} -> {:error, {:upstream_send_failed, reason}}
        end

      {:ok, line} ->
        case do_send(to, line) do
          :ok -> read_until_empty_line(from, to, capture_bytes(cap, line))
          {:error, reason} -> {:error, {:upstream_send_failed, reason}}
        end

      err ->
        err
    end
  end

  defp read_until_crlf(from, acc) do
    case do_recv(from, 1) do
      {:ok, <<c>>} ->
        acc = acc <> <<c>>
        if has_crlf?(acc), do: {:ok, acc}, else: read_until_crlf(from, acc)

      err ->
        err
    end
  end

  defp copy_n(_from, _to, 0, cap), do: {:ok, cap}

  defp copy_n(from, to, n, cap) do
    want = min(n, @recv_chunk)

    case do_recv(from, want) do
      {:ok, bytes} ->
        case do_send(to, bytes) do
          :ok -> copy_n(from, to, n - byte_size(bytes), capture_bytes(cap, bytes))
          {:error, reason} -> {:error, {:upstream_send_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:inbound_recv_failed, reason}}
    end
  end

  # --- socket abstraction (gen_tcp + mock) ---

  defp do_recv({:mock, pid}, len) do
    GenServer.call(pid, {:recv, len, @recv_timeout}, @recv_timeout + 1_000)
  end

  defp do_recv(socket, len), do: :gen_tcp.recv(socket, len, @recv_timeout)

  defp do_send({:mock, pid}, data) do
    GenServer.call(pid, {:send, data})
  end

  defp do_send(socket, data), do: :gen_tcp.send(socket, data)

  # --- capture ---

  defp init_capture({:memory, max}) when is_integer(max) and max >= 0,
    do: {:memory, max, <<>>}

  defp init_capture({:file, path}) do
    {:ok, fd} = File.open(path, [:write, :binary])
    {:file, path, fd}
  end

  defp init_capture(:discard), do: :discard

  defp capture_bytes(:discard, _bytes), do: :discard

  defp capture_bytes({:memory, max, acc}, bytes) do
    remaining = max - byte_size(acc)

    cond do
      remaining <= 0 ->
        {:memory, max, acc}

      byte_size(bytes) <= remaining ->
        {:memory, max, acc <> bytes}

      true ->
        {:memory, max, acc <> binary_part(bytes, 0, remaining)}
    end
  end

  defp capture_bytes({:file, path, fd}, bytes) do
    :ok = IO.binwrite(fd, bytes)
    {:file, path, fd}
  end

  defp finalize_capture({:ok, cap}, _) do
    case cap do
      :discard ->
        {:ok, nil}

      {:memory, _max, acc} ->
        {:ok, acc}

      {:file, path, fd} ->
        File.close(fd)
        {:ok, path}
    end
  end

  defp finalize_capture({:error, _} = err, cap) do
    case cap do
      {:file, _path, fd} -> File.close(fd)
      _ -> :ok
    end

    err
  end
end
