defmodule ReactiveProxy.Proxy.Streaming.Http1BodyTee do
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
          | {:body_tee, ReactiveProxy.Proxy.BodyTee.t()}
          | :discard

  @spec stream(socket :: any, socket :: any, framing, capture_target, keyword) ::
          {:ok, binary | Path.t() | nil, binary}
          | {:ok, binary | Path.t() | nil, binary, term | nil}
          | {:error, term}
  def stream(_from, _to, :no_body, _capture, opts) do
    # `:no_body` requests can still arrive with an `:initial_data` prefix when
    # the inbound packet pipelined the next request behind this one. The whole
    # prefix is leftover for the next request — we don't forward any of it as
    # body since this request has no body.
    leftover = Keyword.get(opts, :initial_data, <<>>)

    case Keyword.fetch(opts, :inspection_buffer) do
      {:ok, ib} -> {:ok, nil, leftover, ib}
      :error -> {:ok, nil, leftover}
    end
  end

  def stream(from, to, framing, capture, opts) do
    cap = init_capture(capture)
    initial = Keyword.get(opts, :initial_data, <<>>)
    ib = Keyword.get(opts, :inspection_buffer)

    result =
      case framing do
        {:length, n} -> stream_length_with_prefix(from, to, n, initial, cap, ib)
        :chunked -> stream_chunked_with_prefix(from, to, initial, cap, ib)
      end

    finalize_capture(result, cap, Keyword.has_key?(opts, :inspection_buffer))
  end

  # When the request parser leaves body bytes in the pipeline buffer (because
  # the inbound packet — TCP segment for plaintext, TLS record for HTTPS —
  # carried both the request head and (part of) the body, plus possibly the
  # start of the next pipelined request), forward up to `n` body bytes and
  # return the rest as `leftover`. The caller pushes the leftover back into
  # the connection's pipeline buffer so the next request iteration parses
  # it instead of dropping bytes (which would cause `:malformed_request_line`
  # on the next request — common with TLS because TLS records aggregate
  # multiple HTTP messages into one record more often than TCP segments do).
  defp stream_length_with_prefix(from, to, n, <<>>, cap, ib) do
    case stream_length(from, to, n, cap, ib) do
      {:ok, cap, ib} -> {:ok, cap, <<>>, ib}
      err -> err
    end
  end

  defp stream_length_with_prefix(from, to, n, prefix, cap, ib) when is_binary(prefix) do
    {to_send, leftover} =
      if byte_size(prefix) > n do
        <<head::binary-size(n), tail::binary>> = prefix
        {head, tail}
      else
        {prefix, <<>>}
      end

    case do_send(to, to_send) do
      :ok ->
        cap = capture_bytes(cap, to_send)
        ib = feed_inspection(ib, to_send)

        case stream_length(from, to, n - byte_size(to_send), cap, ib) do
          {:ok, cap, ib} -> {:ok, cap, leftover, ib}
          err -> err
        end

      {:error, reason} ->
        {:error, {:upstream_send_failed, reason}}
    end
  end

  defp stream_chunked_with_prefix(from, to, <<>>, cap, ib) do
    case stream_chunked(from, to, cap, ib) do
      {:ok, cap, ib} -> {:ok, cap, <<>>, ib}
      err -> err
    end
  end

  defp stream_chunked_with_prefix(from, to, prefix, cap, ib) do
    key = {__MODULE__, :prefix, make_ref()}
    Process.put(key, prefix)

    try do
      case stream_chunked({:prefixed, key, from}, to, cap, ib) do
        {:ok, cap, ib} -> {:ok, cap, Process.get(key, <<>>), ib}
        err -> err
      end
    after
      Process.delete(key)
    end
  end

  # --- length-framed ---

  defp stream_length(_from, _to, 0, cap, ib), do: {:ok, cap, ib}

  defp stream_length(from, to, remaining, cap, ib) do
    want = min(remaining, @recv_chunk)

    case do_recv(from, want) do
      {:ok, bytes} ->
        case do_send(to, bytes) do
          :ok ->
            cap = capture_bytes(cap, bytes)
            ib = feed_inspection(ib, bytes)
            stream_length(from, to, remaining - byte_size(bytes), cap, ib)

          {:error, reason} ->
            {:error, {:upstream_send_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:inbound_recv_failed, reason}}
    end
  end

  # --- chunked ---

  defp stream_chunked(from, to, cap, ib) do
    case read_chunk_size_line(from, <<>>) do
      {:ok, line, size} ->
        case do_send(to, line) do
          :ok ->
            cap = capture_bytes(cap, line)

            if size == 0 do
              # read trailers up to terminating empty CRLF line
              case read_until_empty_line(from, to, cap) do
                {:ok, cap} -> {:ok, cap, ib}
                err -> err
              end
            else
              # read `size` bytes (chunk body — fed to inspection buffer) +
              # trailing CRLF (framing — captured for byte-faithful tee but
              # NOT fed to inspection).
              case copy_n_body(from, to, size, cap, ib) do
                {:ok, cap, ib} ->
                  case copy_n(from, to, 2, cap) do
                    {:ok, cap} -> stream_chunked(from, to, cap, ib)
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

  # Copy `n` body bytes from `from` to `to`, capturing into both the byte-
  # faithful tee (`cap`) and the inspection buffer (`ib`). Used for chunked
  # body bytes and any other byte-faithful body site that also needs
  # InspectionBuffer feeding. Inspection buffer receives **decoded** body
  # bytes only — chunked framing (size lines, trailing CRLFs, trailers) goes
  # through `copy_n` instead.
  defp copy_n_body(_from, _to, 0, cap, ib), do: {:ok, cap, ib}

  defp copy_n_body(from, to, n, cap, ib) do
    want = min(n, @recv_chunk)

    case do_recv(from, want) do
      {:ok, bytes} ->
        case do_send(to, bytes) do
          :ok ->
            cap = capture_bytes(cap, bytes)
            ib = feed_inspection(ib, bytes)
            copy_n_body(from, to, n - byte_size(bytes), cap, ib)

          {:error, reason} ->
            {:error, {:upstream_send_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:inbound_recv_failed, reason}}
    end
  end

  # --- socket abstraction (gen_tcp + ssl + mock) ---

  # Virtual socket that pre-yields a static prefix (stored in the process
  # dictionary keyed by `key`) before reading from the underlying socket.
  # Each recv consumes bytes from the prefix; once empty, recvs go to `inner`.
  defp do_recv({:prefixed, key, inner}, len) do
    case Process.get(key, <<>>) do
      <<>> ->
        do_recv(inner, len)

      buf ->
        cond do
          len == 0 ->
            Process.put(key, <<>>)
            {:ok, buf}

          byte_size(buf) >= len ->
            <<head::binary-size(len), rest::binary>> = buf
            Process.put(key, rest)
            {:ok, head}

          true ->
            Process.put(key, <<>>)

            case do_recv(inner, len - byte_size(buf)) do
              {:ok, more} -> {:ok, buf <> more}
              err -> err
            end
        end
    end
  end

  defp do_recv({:mock, pid}, len) do
    GenServer.call(pid, {:recv, len, @recv_timeout}, @recv_timeout + 1_000)
  end

  defp do_recv(socket, len) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.recv(socket, len, @recv_timeout)

  defp do_recv(socket, len), do: :gen_tcp.recv(socket, len, @recv_timeout)

  # `to: nil` is the capture-only mode: bytes are read from `from` and
  # captured (memory/file/body_tee/inspection_buffer) but never written
  # downstream. Used by the deferred-forward H1 path that pre-buffers the
  # request body before opening the upstream connection.
  defp do_send(nil, _data), do: :ok

  defp do_send({:mock, pid}, data) do
    GenServer.call(pid, {:send, data})
  end

  defp do_send(socket, data) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.send(socket, data)

  defp do_send(socket, data), do: :gen_tcp.send(socket, data)

  # --- capture ---

  defp init_capture({:memory, max}) when is_integer(max) and max >= 0,
    do: {:memory, max, <<>>}

  defp init_capture({:file, path}) do
    {:ok, fd} = File.open(path, [:write, :binary])
    {:file, path, fd}
  end

  defp init_capture({:body_tee, tee}), do: {:body_tee, tee}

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

  defp capture_bytes({:body_tee, tee}, bytes) do
    {:body_tee, ReactiveProxy.Proxy.BodyTee.capture(tee, bytes)}
  end

  # --- inspection buffer feed ---
  #
  # `feed_inspection/2` is the body-only feed for
  # `ReactiveProxy.Proxy.Streaming.InspectionBuffer`. The buffer is allocated
  # by the caller (Forwarder via `maybe_allocate_buffer/3`) and threaded
  # through stream_length / stream_chunked. Returns the (possibly terminal)
  # buffer struct, never `nil` once one was provided. `nil` means the caller
  # didn't request inspection; all feed calls are no-ops.

  defp feed_inspection(nil, _bytes), do: nil

  defp feed_inspection(buf, <<>>), do: buf

  defp feed_inspection(buf, bytes) when is_binary(bytes) do
    case ReactiveProxy.Proxy.Streaming.InspectionBuffer.feed(buf, bytes) do
      {:ok, next} -> next
      {:over_cap, next} -> next
      {:over_time, next} -> next
      {:encoding_unsupported, next} -> next
    end
  end

  defp finalize_capture({:ok, cap, leftover, ib}, _, has_ib?) do
    captured =
      case cap do
        :discard ->
          nil

        {:memory, _max, acc} ->
          acc

        {:file, path, fd} ->
          File.close(fd)
          path

        # Hand the (still-open) tee back to the caller so it can finalize
        # at the right point — typically alongside the response tee in
        # `do_record`. The tee carries its own file FD when in :file mode.
        {:body_tee, tee} ->
          {:body_tee, tee}
      end

    if has_ib? do
      {:ok, captured, leftover, ib}
    else
      {:ok, captured, leftover}
    end
  end

  defp finalize_capture({:error, _} = err, cap, _has_ib?) do
    case cap do
      {:file, _path, fd} -> File.close(fd)
      {:body_tee, tee} -> ReactiveProxy.Proxy.BodyTee.discard(tee)
      _ -> :ok
    end

    err
  end
end
