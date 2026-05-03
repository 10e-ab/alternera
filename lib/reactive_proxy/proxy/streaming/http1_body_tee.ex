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

  @doc """
  Pre-buffer an HTTP/1.1 request body from `socket` for body-matcher
  evaluation, BEFORE the upstream connection is open.

  Used by Phase B of the streaming H1 codec. Reads body bytes (verbatim,
  byte-faithfully) and feeds the inspection buffer with decoded body
  bytes for matcher input. Stops at one of three points:

    * `:full` — body fully captured (length: `n` bytes; chunked:
      terminator chunk read).
    * `:over_cap` — body exceeds the cap. Capture stops at a clean
      framing boundary so the caller can resume forwarding the rest
      via `stream/5` with `framing = resume`. Length: stops after
      exactly `cap_bytes` body bytes. Chunked: stops after the chunk
      whose decoded-size pushes the running total over cap (via the
      inspection buffer's own `:over_cap` transition).

  ## Returns

    * `{:full, body, leftover, ib}` — `body` is the captured byte-faithful
      body (length: raw bytes; chunked: size lines + bodies + CRLFs +
      trailers). `leftover` is any bytes that arrived in the same socket
      read past the body — pipelined-next-request bytes. `ib` is the
      inspection buffer in `:buffering` state (caller calls `complete/1`).
    * `{:over_cap, prefix, leftover, ib, resume}` — `prefix` is the
      byte-faithful captured prefix. `leftover` is body-continuation
      bytes that arrived in the same socket read past the prefix — the
      caller passes them as `initial_data` to the resume `stream/5`
      call. `ib` is in a terminal state (`:over_cap` typically; caller
      calls `release/1` or `complete/1` which fires `:skipped`).
      `resume` is `{:length, remaining_n}` or `:chunked`.
    * `{:error, reason}` — caller is responsible for releasing the
      inspection buffer (if one was passed via opts).

  ## Options

    * `:initial_data` — bytes already read from the socket (typically
      from `state.pipeline_buffer`); consumed before reading more.
    * `:inspection_buffer` — `InspectionBuffer.t()` to feed body bytes
      into. Required for the `:over_cap` branch to fire correctly,
      since the cap decision is driven by the buffer's `:over_cap`
      state transition.
  """
  @spec pre_buffer(socket :: any, framing, non_neg_integer, keyword) ::
          {:full, binary, binary, term | nil}
          | {:over_cap, binary, binary, term | nil, framing}
          | {:error, term}
  def pre_buffer(from, {:length, n}, cap_bytes, opts) do
    initial = Keyword.get(opts, :initial_data, <<>>)
    ib = Keyword.get(opts, :inspection_buffer)

    if n <= cap_bytes do
      pre_buffer_length_full(from, n, initial, ib)
    else
      pre_buffer_length_over_cap(from, n, cap_bytes, initial, ib)
    end
  end

  def pre_buffer(from, :chunked, cap_bytes, opts) do
    initial = Keyword.get(opts, :initial_data, <<>>)
    ib = Keyword.get(opts, :inspection_buffer)

    key = {__MODULE__, :prefix, make_ref()}
    Process.put(key, initial)

    try do
      case do_pre_buffer_chunked({:prefixed, key, from}, cap_bytes, <<>>, ib) do
        {:full, captured, ib} ->
          {:full, captured, Process.get(key, <<>>), ib}

        {:over_cap, captured, ib} ->
          {:over_cap, captured, Process.get(key, <<>>), ib, :chunked}

        {:error, _} = err ->
          err
      end
    after
      Process.delete(key)
    end
  end

  defp pre_buffer_length_full(_from, 0, prefix, ib),
    do: {:full, <<>>, prefix, ib}

  defp pre_buffer_length_full(from, n, prefix, ib) do
    cond do
      byte_size(prefix) >= n ->
        <<body::binary-size(n), leftover::binary>> = prefix
        ib = feed_inspection(ib, body)
        {:full, body, leftover, ib}

      true ->
        ib = feed_inspection(ib, prefix)
        need = n - byte_size(prefix)

        case read_exact(from, need, <<>>, ib) do
          {:ok, more, ib} -> {:full, prefix <> more, <<>>, ib}
          {:error, _} = err -> err
        end
    end
  end

  defp pre_buffer_length_over_cap(from, n, cap, prefix, ib) do
    remaining_n = n - cap

    cond do
      byte_size(prefix) >= cap ->
        <<head::binary-size(cap), tail::binary>> = prefix
        ib = feed_inspection(ib, head)
        {:over_cap, head, tail, ib, {:length, remaining_n}}

      true ->
        ib = feed_inspection(ib, prefix)
        need = cap - byte_size(prefix)

        case read_exact(from, need, <<>>, ib) do
          {:ok, more, ib} -> {:over_cap, prefix <> more, <<>>, ib, {:length, remaining_n}}
          {:error, _} = err -> err
        end
    end
  end

  defp read_exact(_from, 0, acc, ib), do: {:ok, acc, ib}

  defp read_exact(from, remaining, acc, ib) do
    want = min(remaining, @recv_chunk)

    case do_recv(from, want) do
      {:ok, bytes} ->
        ib = feed_inspection(ib, bytes)
        read_exact(from, remaining - byte_size(bytes), acc <> bytes, ib)

      {:error, reason} ->
        {:error, {:inbound_recv_failed, reason}}
    end
  end

  defp do_pre_buffer_chunked(from, cap, captured, ib) do
    case read_chunk_size_line(from, <<>>) do
      {:ok, line, 0} ->
        captured = captured <> line

        case read_trailers_capture(from, captured) do
          {:ok, captured} -> {:full, captured, ib}
          {:error, _} = err -> err
        end

      {:ok, line, size} ->
        captured = captured <> line

        case read_n_capture(from, size) do
          {:ok, body_bytes} ->
            captured = captured <> body_bytes
            ib = feed_inspection(ib, body_bytes)

            case read_n_capture(from, 2) do
              {:ok, crlf} ->
                captured = captured <> crlf

                if ib_over_cap?(ib) do
                  {:over_cap, captured, ib}
                else
                  do_pre_buffer_chunked(from, cap, captured, ib)
                end

              {:error, reason} ->
                {:error, {:inbound_recv_failed, reason}}
            end

          {:error, reason} ->
            {:error, {:inbound_recv_failed, reason}}
        end

      {:error, _} = err ->
        err
    end
  end

  # The chunked cap decision is driven by the inspection buffer's own
  # `:over_cap` (decoded size >= cap) state transition. Without an IB
  # the chunked path runs to the terminator regardless of cap_bytes —
  # tests can pass `cap_bytes = :infinity` to make this explicit, but
  # in production callers always supply an IB.
  defp ib_over_cap?(nil), do: false
  defp ib_over_cap?(%{state: :over_cap}), do: true
  defp ib_over_cap?(%{state: :over_time}), do: true
  defp ib_over_cap?(%{state: :encoding_unsupported}), do: true
  defp ib_over_cap?(_), do: false

  defp read_n_capture(_from, 0), do: {:ok, <<>>}
  defp read_n_capture(from, n), do: read_n_acc(from, n, <<>>)

  defp read_n_acc(_from, 0, acc), do: {:ok, acc}

  defp read_n_acc(from, n, acc) do
    want = min(n, @recv_chunk)

    case do_recv(from, want) do
      {:ok, bytes} -> read_n_acc(from, n - byte_size(bytes), acc <> bytes)
      err -> err
    end
  end

  defp read_trailers_capture(from, captured) do
    case read_until_crlf(from, <<>>) do
      {:ok, "\r\n" = line} -> {:ok, captured <> line}
      {:ok, line} -> read_trailers_capture(from, captured <> line)
      err -> err
    end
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
