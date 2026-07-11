defmodule ReactiveProxy.Proxy.Streaming.InspectionBuffer do
  @moduledoc """
  Bounded body buffer for evaluating mock body matchers, body predicates,
  and inline test assertions on the streaming forwarding path.

  Implements the contract at `specs/023-streaming-proxy/contracts/inspection-buffer.md`
  (FR-029a..h).

  ## API

      allocate(cap_bytes, encoding, opts) :: buffer
      feed(buffer, chunk) :: {:ok, buffer} | {:over_cap, buffer}
                          | {:over_time, buffer} | {:encoding_unsupported, buffer}
      complete(buffer)    :: {:ok, decoded_view} | {:skip, reason}
      release(buffer)     :: :ok

  Encodings: `:identity | :gzip | :deflate | :br | :zstd`. Anything else
  transitions to `:encoding_unsupported` immediately.

  ## Options for `allocate/3`

    * `:tenant_id` — opaque, surfaced in telemetry metadata.
    * `:timeout_ms` — wall-clock budget after which `feed/2` returns
      `{:over_time, _}`. Default `5_000`. Use `:infinity` to disable.

  ## Behavior

  Cap applies to **decoded** size, not wire size — compressed bodies that
  decompress to >cap will exceed even when their wire bytes fit. The
  decompressor runs incrementally so `:over_cap` is detected mid-stream.

  Once a buffer enters a terminal non-`:complete` state (`:over_cap`,
  `:over_time`, `:encoding_unsupported`), further `feed/2` calls are no-ops
  that re-return the same terminal tuple. The decompressor state is
  released and the decoded buffer is dropped.

  ## Telemetry

    * `[:reactive_proxy, :streaming, :body_inspection, :buffered]` on
      `:complete`, with measurements `decoded_size`, `wire_size`,
      `decompression_ns`, `total_buffer_ns` and metadata `tenant_id`,
      `encoding`.
    * `[:reactive_proxy, :streaming, :body_inspection, :skipped]` on any
      non-`:complete` terminal, with measurements `decoded_size_at_skip`,
      `wire_size_at_skip` and metadata `tenant_id`, `reason`, `cap_bytes`,
      `encoding`.

  Both events fire at most once per buffer lifecycle.
  """

  alias ReactiveProxy.Proxy.Streaming.Compression

  @type encoding :: :identity | :gzip | :deflate | :br | :zstd
  @type state ::
          :buffering
          | :complete
          | :over_cap
          | :over_time
          | :encoding_unsupported
          | :released

  @type t :: %__MODULE__{
          cap_bytes: non_neg_integer(),
          encoding: atom(),
          decompressor: term() | nil,
          decoded: iodata(),
          decoded_size: non_neg_integer(),
          wire_size: non_neg_integer(),
          state: state(),
          started_at_ns: integer(),
          timeout_ms: pos_integer() | :infinity,
          tenant_id: term(),
          decompression_ns: non_neg_integer(),
          telemetry_emitted?: boolean()
        }

  defstruct cap_bytes: 0,
            encoding: :identity,
            decompressor: nil,
            decoded: [],
            decoded_size: 0,
            wire_size: 0,
            state: :buffering,
            started_at_ns: 0,
            timeout_ms: 5_000,
            tenant_id: nil,
            decompression_ns: 0,
            telemetry_emitted?: false,
            release_flag: nil,
            telemetry_flag: nil

  @default_timeout_ms 5_000

  @doc """
  Allocate a new inspection buffer with the given decoded-size cap and
  expected `Content-Encoding`.
  """
  @spec allocate(non_neg_integer(), atom(), keyword()) :: t()
  def allocate(cap_bytes, encoding, opts \\ [])
      when is_integer(cap_bytes) and cap_bytes >= 0 and is_atom(encoding) do
    base = %__MODULE__{
      cap_bytes: cap_bytes,
      encoding: encoding,
      started_at_ns: System.monotonic_time(:nanosecond),
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms),
      tenant_id: Keyword.get(opts, :tenant_id),
      release_flag: :atomics.new(1, signed: false),
      telemetry_flag: :atomics.new(1, signed: false)
    }

    case Compression.init(encoding) do
      {:ok, decompressor} ->
        %{base | decompressor: decompressor}

      {:error, :unsupported} ->
        # Terminal state, but expose telemetry only when the caller drops
        # the buffer (via complete/1 or release/1) so the lifecycle is
        # observed exactly once.
        %{base | state: :encoding_unsupported, decompressor: nil}
    end
  end

  @doc """
  Feed `chunk` (wire bytes) into the buffer. The chunk is decompressed
  per the buffer's encoding before being appended to the decoded view.
  """
  @spec feed(t(), binary()) ::
          {:ok, t()}
          | {:over_cap, t()}
          | {:over_time, t()}
          | {:encoding_unsupported, t()}
  def feed(%__MODULE__{state: :encoding_unsupported} = buf, _chunk),
    do: {:encoding_unsupported, buf}

  def feed(%__MODULE__{state: :over_cap} = buf, _chunk), do: {:over_cap, buf}

  def feed(%__MODULE__{state: :over_time} = buf, _chunk), do: {:over_time, buf}

  def feed(%__MODULE__{state: :complete} = buf, _chunk), do: {:ok, buf}

  def feed(%__MODULE__{state: :released} = buf, _chunk),
    do: {:error, {:released, buf}}

  def feed(%__MODULE__{state: :buffering} = buf, chunk) when is_binary(chunk) do
    cond do
      released?(buf) ->
        # Same shape as the `state: :released` clause above so callers that
        # match `{_tag, buf}` bind `buf` to the buffer, not the atom `:released`.
        {:error, {:released, buf}}

      timed_out?(buf) ->
        {:over_time, transition_to(buf, :over_time)}

      true ->
        do_feed(buf, chunk)
    end
  end

  # Wire-input slice size. A single `feed/2` call can hand us the WHOLE request
  # body as one chunk (the H1 prebuffer path does), and `Compression.feed`
  # decompresses its entire input in one shot — so a gzip bomb whose WIRE size
  # fits under the cap (e.g. 1 MiB) would inflate ~1000:1 to ~1 GiB in the
  # forwarder process BEFORE the cap check below ever runs. Feed the wire bytes
  # in bounded slices and re-check the cap between slices so the buffer trips
  # `:over_cap` and stops decompressing; peak decoded memory is bounded to
  # cap + one slice's inflation instead of the whole bomb. Matches the H2 path's
  # per-DATA-frame granularity.
  @feed_slice_bytes 16_384

  defp do_feed(buf, chunk) when byte_size(chunk) <= @feed_slice_bytes do
    feed_slice(buf, chunk)
  end

  defp do_feed(buf, chunk) do
    slice = binary_part(chunk, 0, @feed_slice_bytes)
    rest = binary_part(chunk, @feed_slice_bytes, byte_size(chunk) - @feed_slice_bytes)

    case feed_slice(buf, slice) do
      {:ok, new_buf} -> do_feed(new_buf, rest)
      # Terminal (:over_cap / :encoding_unsupported): stop — the remaining wire
      # bytes are never decompressed, so the bomb can't run away.
      terminal -> terminal
    end
  end

  defp feed_slice(%__MODULE__{decompressor: decomp} = buf, chunk) do
    {decompression_ns, result} =
      :timer.tc(fn -> Compression.feed(decomp, chunk) end, :native)

    decompression_ns =
      decompression_ns
      |> System.convert_time_unit(:native, :nanosecond)

    case result do
      {:ok, decoded_chunk, next_decomp} ->
        new_decoded_size = buf.decoded_size + byte_size(decoded_chunk)

        new_buf = %{
          buf
          | decompressor: next_decomp,
            wire_size: buf.wire_size + byte_size(chunk),
            decompression_ns: buf.decompression_ns + decompression_ns
        }

        if new_decoded_size >= buf.cap_bytes and byte_size(decoded_chunk) > 0 do
          # `>=` semantics: a chunk landing exactly at the cap pushes the
          # buffer into :over_cap. Empty decoded chunks don't trip the cap.
          {:over_cap, transition_to(new_buf, :over_cap)}
        else
          new_buf = %{
            new_buf
            | decoded: [new_buf.decoded | decoded_chunk],
              decoded_size: new_decoded_size
          }

          {:ok, new_buf}
        end

      {:error, _reason} ->
        {:encoding_unsupported, transition_to(buf, :encoding_unsupported)}
    end
  end

  @doc """
  Finalize the buffer: returns the decoded view (`{:ok, binary}`) on
  success, or `{:skip, reason}` if the buffer ended in any non-complete
  terminal state.

  Emits the `:buffered` or `:skipped` telemetry event exactly once per
  buffer lifecycle, then releases the decompressor.
  """
  @spec complete(t()) :: {:ok, binary()} | {:skip, atom()}
  def complete(%__MODULE__{state: :buffering} = buf) do
    if timed_out?(buf) do
      buf = transition_to(buf, :over_time)

      {:skip, :over_time}
      |> finalize(buf)
    else
      decoded = buf.decoded |> IO.iodata_to_binary()
      buf = %{buf | state: :complete}
      _ = release_decompressor(buf)

      total_buffer_ns = System.monotonic_time(:nanosecond) - buf.started_at_ns

      maybe_emit_buffered(buf, total_buffer_ns)
      {:ok, decoded}
    end
  end

  def complete(%__MODULE__{state: :complete} = buf) do
    {:ok, IO.iodata_to_binary(buf.decoded)}
    |> finalize(buf)
  end

  def complete(%__MODULE__{state: terminal} = buf)
      when terminal in [:over_cap, :over_time, :encoding_unsupported] do
    finalize({:skip, terminal}, buf)
  end

  @doc """
  Return the current decoded view as a binary without firing telemetry,
  finalizing the buffer, or releasing the decompressor.

  Used by Phase B when matchers need the decoded body for evaluation
  before the buffer's lifecycle ends — e.g. for chunked transfer-encoded
  requests, the byte-faithful captured bytes carry chunk framing, but
  matchers need the body content. Returns `{:skip, terminal}` if the
  buffer is in any non-success terminal state.
  """
  @spec peek_decoded(t()) :: {:ok, binary()} | {:skip, atom()}
  def peek_decoded(%__MODULE__{state: :buffering} = buf),
    do: {:ok, IO.iodata_to_binary(buf.decoded)}

  def peek_decoded(%__MODULE__{state: :complete} = buf),
    do: {:ok, IO.iodata_to_binary(buf.decoded)}

  def peek_decoded(%__MODULE__{state: terminal})
      when terminal in [:over_cap, :over_time, :encoding_unsupported, :released],
      do: {:skip, terminal}

  @doc """
  Release any underlying decompressor resources and discard the decoded
  buffer. After `release/1`, `feed/2` returns an error tuple — never
  `{:ok, _}`.
  """
  @spec release(t()) :: :ok
  def release(%__MODULE__{} = buf) do
    if buf.release_flag, do: :atomics.put(buf.release_flag, 1, 1)
    _ = release_decompressor(buf)
    :ok
  end

  defp released?(%__MODULE__{release_flag: nil}), do: false

  defp released?(%__MODULE__{release_flag: ref}) do
    :atomics.get(ref, 1) == 1
  end

  ## Internal helpers ------------------------------------------------------

  defp transition_to(%__MODULE__{} = buf, terminal_state) do
    # Drop the partially-decoded buffer (FR: "memory released — there is no
    # point retaining a partial buffer once matchers will skip").
    %{
      buf
      | state: terminal_state,
        decoded: [],
        decoded_size: buf.decoded_size,
        decompressor: nil
    }
    |> tap(fn _ -> release_decompressor_state(buf.decompressor) end)
  end

  defp release_decompressor(%__MODULE__{decompressor: nil}), do: :ok

  defp release_decompressor(%__MODULE__{decompressor: decomp}),
    do: release_decompressor_state(decomp)

  defp release_decompressor_state(nil), do: :ok

  defp release_decompressor_state(decomp) do
    _ = Compression.finish(decomp)
    :ok
  end

  defp timed_out?(%__MODULE__{timeout_ms: :infinity}), do: false

  defp timed_out?(%__MODULE__{timeout_ms: timeout_ms, started_at_ns: started_at_ns}) do
    elapsed_ms = (System.monotonic_time(:nanosecond) - started_at_ns) / 1_000_000
    elapsed_ms > timeout_ms
  end

  ## Telemetry -------------------------------------------------------------

  defp finalize({:ok, _decoded} = result, %__MODULE__{} = buf) do
    total_buffer_ns = System.monotonic_time(:nanosecond) - buf.started_at_ns
    maybe_emit_buffered(buf, total_buffer_ns)
    result
  end

  defp finalize({:skip, reason} = result, %__MODULE__{} = buf) do
    maybe_emit_skipped(buf, reason)
    result
  end

  defp maybe_emit_buffered(%__MODULE__{telemetry_emitted?: true}, _ns), do: :ok

  defp maybe_emit_buffered(%__MODULE__{} = buf, total_buffer_ns) do
    if claim_telemetry(buf) do
      :telemetry.execute(
        [:reactive_proxy, :streaming, :body_inspection, :buffered],
        %{
          decoded_size: buf.decoded_size,
          wire_size: buf.wire_size,
          decompression_ns: buf.decompression_ns,
          total_buffer_ns: total_buffer_ns
        },
        %{
          tenant_id: buf.tenant_id,
          encoding: buf.encoding
        }
      )
    end

    :ok
  end

  defp maybe_emit_skipped(%__MODULE__{telemetry_emitted?: true}, _reason), do: :ok

  defp maybe_emit_skipped(%__MODULE__{} = buf, reason) do
    if claim_telemetry(buf) do
      :telemetry.execute(
        [:reactive_proxy, :streaming, :body_inspection, :skipped],
        %{
          decoded_size_at_skip: buf.decoded_size,
          wire_size_at_skip: buf.wire_size
        },
        %{
          tenant_id: buf.tenant_id,
          reason: reason,
          cap_bytes: buf.cap_bytes,
          encoding: buf.encoding
        }
      )
    end

    :ok
  end

  # Atomic CAS on the telemetry flag — `true` if this caller wins the
  # race and should emit, `false` if telemetry has already been emitted
  # for this buffer. Buffers allocated before `telemetry_flag` was added
  # (or in tests bypassing `allocate/3`) have `nil`; treat as "go ahead"
  # — there is no shared state to race on.
  defp claim_telemetry(%__MODULE__{telemetry_flag: nil}), do: true

  defp claim_telemetry(%__MODULE__{telemetry_flag: ref}) do
    :atomics.compare_exchange(ref, 1, 0, 1) == :ok
  end
end
