defmodule AlterneraProxy.Compression do
  @moduledoc """
  Handles HTTP content compression and decompression.

  Supports the following encodings:
  - gzip / x-gzip
  - deflate
  - br (Brotli)
  - zstd (Zstandard)
  - identity (passthrough)

  Used to:
  1. Decompress response bodies for storage/inspection
  2. Recompress bodies before sending to clients

  Streaming decompression is supported for gzip, deflate, brotli, and zstd via
  `streaming_decompress_init/1`, `streaming_decompress_chunk/2`, and
  `streaming_decompress_finish/1`. Streaming compression is supported for gzip
  and deflate only.
  """

  require Logger

  alias AlterneraProxy.Compression.ZstdFrames

  @type encoding :: String.t()
  @type compress_result :: {:ok, binary()} | {:error, term()}
  @type decompress_result :: {:ok, binary()} | {:error, term()}

  @supported_encodings ["gzip", "x-gzip", "deflate", "br", "zstd"]

  # THE serve-time content-coding vocabulary: the codings a mock can be
  # re-compressed with before it is served (`compress/2` produces all four).
  # Every surface that names them derives from this list — `TestExecutor`'s
  # `negotiate/2` candidates, the creation-time filter in `TestFromExchange`,
  # the `Test.response_content_encoding` constraint, the editor's "Serve
  # compressed as" picker and the MCP tool descriptions — so the vocabulary is
  # edited in one place.
  #
  # The ORDER is load-bearing: `negotiate/2` breaks q-value ties by the first
  # candidate, and gzip must stay first because it is by far the cheapest to
  # produce. `identity` and the `x-gzip` alias are deliberately absent: neither
  # is a coding a mock is stored as.
  @serve_time_encodings ["gzip", "br", "zstd", "deflate"]

  # Output buffer per NIF call for ezstd streaming decompression: one call
  # decodes at most this much, and `zstd_decompress_segment/6` calls again
  # for the rest. It is also the most a zstd decode can overrun its output
  # budget by. 128 KB.
  @zstd_decompress_buf_size 131_072

  @doc """
  Whether an `Accept-Encoding` request header value accepts `encoding`
  (RFC 9110 §12.5.3).

  A missing or empty header accepts nothing here: the RFC lets a server pick
  any coding then, but a client that did not ask (curl without
  `--compressed`, a raw socket) expects identity, and the callers of this
  function use it to decide whether to *add* compression to a response that
  is stored uncompressed — identity is the safe reading. `*` stands for every
  coding not named explicitly; a `q=0` refuses; `x-gzip` and `gzip` are the
  same coding.

  ## Examples

      iex> AlterneraProxy.Compression.accepted?("gzip, deflate, br", "gzip")
      true
      iex> AlterneraProxy.Compression.accepted?("br;q=1.0, gzip;q=0", "gzip")
      false
      iex> AlterneraProxy.Compression.accepted?("*", "zstd")
      true
      iex> AlterneraProxy.Compression.accepted?(nil, "gzip")
      false
  """
  @spec accepted?(String.t() | nil, encoding()) :: boolean()
  def accepted?(accept_encoding, encoding) when is_binary(accept_encoding) do
    quality(parse_accept_encoding(accept_encoding), canonical_coding(encoding)) > 0
  end

  def accepted?(_accept_encoding, _encoding), do: false

  @doc """
  Picks the coding a client prefers among `candidates`, from its
  `Accept-Encoding` header value, or `nil` when it accepts none of them.

  The client's `q` decides; among equally weighted codings the FIRST candidate
  wins, so callers pass candidates in their own order of preference (gzip is
  by far the cheapest to produce). Codings covered only by `*` inherit its
  weight. A missing or empty header picks nothing, for the same reason
  `accepted?/2` refuses it.

  ## Examples

      iex> AlterneraProxy.Compression.negotiate("gzip, deflate, br", ["gzip", "br", "zstd", "deflate"])
      "gzip"
      iex> AlterneraProxy.Compression.negotiate("gzip;q=0.5, br", ["gzip", "br", "zstd", "deflate"])
      "br"
      iex> AlterneraProxy.Compression.negotiate("*, gzip;q=0", ["gzip", "br"])
      "br"
      iex> AlterneraProxy.Compression.negotiate("identity", ["gzip", "br"])
      nil
  """
  @spec negotiate(String.t() | nil, [encoding()]) :: encoding() | nil
  def negotiate(accept_encoding, candidates)
      when is_binary(accept_encoding) and is_list(candidates) do
    entries = parse_accept_encoding(accept_encoding)

    candidates
    |> Enum.map(&{&1, quality(entries, canonical_coding(&1))})
    |> Enum.filter(fn {_coding, q} -> q > 0 end)
    |> Enum.max_by(fn {_coding, q} -> q end, fn -> nil end)
    |> case do
      {coding, _q} -> coding
      nil -> nil
    end
  end

  def negotiate(_accept_encoding, _candidates), do: nil

  defp parse_accept_encoding(accept_encoding) do
    accept_encoding
    |> String.split(",", trim: true)
    |> Enum.map(&parse_accept_entry/1)
    |> Enum.reject(&is_nil/1)
  end

  # The client's weight for a coding: its own entry, else the wildcard's,
  # else nothing.
  defp quality(entries, coding) do
    case List.keyfind(entries, coding, 0) do
      {_coding, q} ->
        q

      nil ->
        case List.keyfind(entries, "*", 0) do
          {"*", q} -> q
          nil -> 0.0
        end
    end
  end

  @doc """
  The canonical token for a `Content-Encoding` or `Accept-Encoding` coding:
  trimmed, downcased, with the `x-gzip` alias resolved to `gzip`.

  `*` keeps its wildcard meaning and a blank or missing value is `identity`.

  ## Examples

      iex> AlterneraProxy.Compression.canonical_coding(" X-Gzip ")
      "gzip"
      iex> AlterneraProxy.Compression.canonical_coding("BR")
      "br"
      iex> AlterneraProxy.Compression.canonical_coding(nil)
      "identity"
  """
  @spec canonical_coding(String.t() | nil) :: String.t()
  def canonical_coding(encoding),
    do: encoding |> normalize_encoding() |> normalize_accept_coding()

  defp parse_accept_entry(entry) do
    case entry |> String.trim() |> String.split(";", trim: true) |> Enum.map(&String.trim/1) do
      [] ->
        nil

      ["" | _] ->
        nil

      [coding | params] ->
        q =
          Enum.find_value(params, 1.0, fn param ->
            case String.split(param, "=", parts: 2) do
              [key, value] -> if String.downcase(String.trim(key)) == "q", do: parse_q(value)
              _ -> nil
            end
          end)

        {normalize_accept_coding(coding), q}
    end
  end

  # Only gzip has an alias; `*` and identity stay as written so `*` keeps its
  # wildcard meaning and identity never matches a real coding.
  defp normalize_accept_coding("*"), do: "*"

  defp normalize_accept_coding(coding) do
    case String.downcase(coding) do
      "x-gzip" -> "gzip"
      other -> other
    end
  end

  defp parse_q(value) do
    case Float.parse(String.trim(value)) do
      {q, _rest} -> q
      :error -> 0.0
    end
  end

  @doc """
  The codings a mock's body can be re-compressed with at serve time, in the
  order `negotiate/2` should be offered them (see `@serve_time_encodings`).

  ## Examples

      iex> AlterneraProxy.Compression.serve_time_encodings()
      ["gzip", "br", "zstd", "deflate"]
  """
  @spec serve_time_encodings() :: [String.t()]
  def serve_time_encodings, do: @serve_time_encodings

  @doc """
  Checks if the given encoding is supported for compression/decompression.
  """
  @spec supported?(encoding()) :: boolean()
  def supported?(encoding) when is_binary(encoding) do
    encoding in @supported_encodings
  end

  def supported?(_), do: false

  # =============================================================================
  # Compression
  # =============================================================================

  @doc """
  Compresses a binary using the specified encoding.

  ## Examples

      iex> {:ok, compressed} = AlterneraProxy.Compression.compress("hello world", "gzip")
      iex> is_binary(compressed)
      true

      iex> AlterneraProxy.Compression.compress("hello", "unknown")
      {:error, :unsupported_encoding}

  ## Options

    * `:brotli_quality` — 0..11, default 11 (the library's maximum; slow on
      large bodies). A serve-time caller passes a CDN-style 4–6.
    * `:zstd_level` — zstd compression level, default 1.
  """
  @spec compress(iodata(), encoding(), keyword()) :: compress_result()
  def compress(data, encoding, opts \\ [])

  def compress(data, encoding, opts) when is_binary(data) do
    do_compress(data, normalize_encoding(encoding), opts)
  end

  def compress(data, encoding, opts) when is_list(data) do
    compress(IO.iodata_to_binary(data), encoding, opts)
  end

  defp do_compress(data, "gzip", _opts), do: {:ok, :zlib.gzip(data)}
  defp do_compress(data, "x-gzip", _opts), do: {:ok, :zlib.gzip(data)}
  defp do_compress(data, "deflate", _opts), do: compress_deflate(data)
  defp do_compress(data, "br", opts), do: compress_brotli(data, opts)
  defp do_compress(data, "zstd", opts), do: compress_zstd(data, opts)
  defp do_compress(_data, "identity", _opts), do: {:error, :identity_no_compression}
  defp do_compress(_data, _encoding, _opts), do: {:error, :unsupported_encoding}

  defp compress_deflate(data) do
    z = :zlib.open()

    try do
      :zlib.deflateInit(z)
      compressed = :zlib.deflate(z, data, :finish)
      :zlib.deflateEnd(z)
      {:ok, IO.iodata_to_binary(compressed)}
    rescue
      e -> {:error, {:deflate_error, e}}
    after
      :zlib.close(z)
    end
  end

  # Input per call to the brotli encoder NIF. `:brotli.encode/2` cannot be
  # used: the NIF runs `BrotliEncoderCompressStream` once, with no room for
  # output, and returns `true` whatever input it left unread. The encoder reads
  # until its input block is full and stops there while compressed output is
  # waiting, so the 1.25 MiB pieces `:brotli.encode/2` feeds lost their tail
  # whenever a metablock was emitted inside one: a body that decoded short with
  # no error (12 MiB of zeros at quality 5 lost 720 KiB), or `:nf` when the
  # final call could not finish the stream. A piece no larger than the smallest
  # input block (16 KiB, quality 2–3; it is 64 KiB or more above that, the
  # window size at 0–1) is always read whole when the output is taken after
  # every call, which `:brotli_encoder` does.
  @brotli_encode_slice 16 * 1024

  # The output buffer of a streaming zstd context (`streaming_compress_init/2`).
  @zstd_out_buffer 128 * 1024

  defp compress_brotli(data, opts) do
    encoder_opts =
      case Keyword.get(opts, :brotli_quality) do
        quality when is_integer(quality) and quality in 0..11 -> %{quality: quality}
        _ -> %{}
      end

    encoder = :brotli_encoder.new(Map.put(encoder_opts, :size_hint, byte_size(data)))

    with {:ok, body} <- brotli_encode_slices(encoder, data, []),
         {:ok, tail} <- brotli_encode_finish(encoder, []),
         compressed = IO.iodata_to_binary([body | tail]),
         :ok <- verify_brotli(compressed, data) do
      {:ok, compressed}
    else
      {:error, reason} ->
        Logger.error(
          "[Compression] brotli compress of #{byte_size(data)} B failed: #{inspect(reason)}"
        )

        {:error, {:brotli_error, reason}}
    end
  end

  defp brotli_encode_slices(_encoder, <<>>, acc), do: {:ok, acc}

  defp brotli_encode_slices(encoder, data, acc) do
    slice = min(byte_size(data), @brotli_encode_slice)
    <<chunk::binary-size(^slice), rest::binary>> = data

    case :brotli_encoder.append(encoder, chunk) do
      {:ok, out} -> brotli_encode_slices(encoder, rest, [acc | out])
      :error -> {:error, :encode_failed}
    end
  end

  # The last metablock may not fit one call either; finishing again with no
  # input takes the rest. A call that ends unfinished and produced nothing
  # would never finish.
  defp brotli_encode_finish(encoder, acc) do
    case :brotli_encoder.finish(encoder) do
      {:ok, out} ->
        cond do
          :brotli_encoder.is_finished(encoder) -> {:ok, [acc | out]}
          IO.iodata_length(out) == 0 -> {:error, :not_finished}
          true -> brotli_encode_finish(encoder, [acc | out])
        end

      :error ->
        {:error, :finish_failed}
    end
  end

  # The NIF cannot say whether it read all of its input, so the slicing above
  # rests on how this version of the encoder buffers. Decoding the result
  # turns any input it still drops into an error instead of a short body. It
  # costs a decode — far cheaper than the encode — and one more copy of the
  # body.
  defp verify_brotli(compressed, data) do
    case decompress_capped(compressed, "br", max(byte_size(data), 1)) do
      {:ok, ^data} -> :ok
      {:ok, decoded} -> {:error, {:round_trip_mismatch, byte_size(data), byte_size(decoded)}}
      {:error, reason} -> {:error, {:round_trip_failed, reason}}
    end
  end

  defp compress_zstd(data, opts) do
    # ezstd.compress/2 returns binary on success or {:error, reason} on failure
    # (e.g. {:error, :badarg} for non-binary input). It does NOT raise — rescue
    # is a belt-and-suspenders guard for unexpected NIF behaviour only.
    level =
      case Keyword.get(opts, :zstd_level) do
        level when is_integer(level) -> level
        _ -> 1
      end

    case :ezstd.compress(data, level) do
      compressed when is_binary(compressed) ->
        {:ok, compressed}

      {:error, reason} ->
        Logger.warning("[Compression] zstd compress error: #{inspect(reason)}")
        {:error, {:zstd_error, reason}}

      # Defensive catch-all — not reachable in unit tests without NIF mocking
      other ->
        Logger.warning("[Compression] zstd compress unexpected result: #{inspect(other)}")
        {:error, {:zstd_unexpected_result, other}}
    end
  rescue
    e ->
      Logger.error("[Compression] zstd compress error: #{inspect(e)}")
      {:error, {:zstd_nif_crash, e}}
  end

  # Input slice size for capped decompression. For gzip and deflate small
  # slices are what bounds the per-call transient output (worst case ≈ slice
  # × the deflate ratio of ~1032). Brotli and zstd have no such ratio — a
  # few bytes of either decode to megabytes — so their decoders take the
  # output budget themselves (`decompress_slice/3`).
  @capped_decompress_slice 16 * 1024

  @doc """
  Decompress with an output-size ceiling, for the storage/recording path
  (docs/WS_RECORDER_DROP_RETHINK.md audit): a 64 KB gzip bomb can legally
  inflate to gigabytes, and decompressing it in one call would materialize
  all of it.

  Feeds the input through the streaming decompressor in
  #{@capped_decompress_slice}-byte slices and aborts with
  `{:error, :decompressed_too_large}` once the output exceeds `max_bytes`.
  Peak memory ≈ `max_bytes` + the overrun `streaming_decompress_chunk_capped/3`
  documents.

  Input that stops before the end of its compressed stream — a truncated
  body — is `{:error, :incomplete_stream}`, never the part that decoded:
  the callers store, serve and replay the result as the whole body. An
  empty input is `{:ok, ""}` for every coding, since a `HEAD`, `204` or
  `304` response carries a `Content-Encoding` with no body to decode.

  Bytes after the end of the stream are an error too, with one exception:
  a gzip body followed only by zero bytes decodes as if the zeros were not
  there, as GNU gzip reads it.

  A `deflate` body is read as the zlib format or as raw deflate, chosen by
  its first two bytes (`streaming_decompress_init/1`). A raw body can start
  with two bytes that pass as a zlib header, so a body that fails as the
  one it was taken for is decoded again, whole, as the other.
  """
  @spec decompress_capped(binary(), encoding(), pos_integer()) :: decompress_result()
  def decompress_capped(data, encoding, max_bytes)
      when is_binary(data) and is_integer(max_bytes) and max_bytes > 0 do
    case normalize_encoding(encoding) do
      "identity" ->
        {:ok, data}

      _normalized when data == <<>> ->
        {:ok, <<>>}

      normalized ->
        data
        |> capped_decode(normalized, max_bytes)
        |> retry_without_zero_padding(data, normalized, max_bytes)
        |> retry_other_deflate(data, normalized, max_bytes)
        |> report_unfinished(data, normalized)
    end
  end

  # `{:unfinished, reason, decoded_bytes}` is a stream that failed at finish;
  # `report_unfinished/3` logs it once, whatever the retries did.
  defp capped_decode(data, encoding, max_bytes) do
    with {:ok, stream} <- streaming_decompress_init(encoding),
         do: capped_run(stream, data, max_bytes)
  end

  defp capped_run(stream, data, max_bytes) do
    case streaming_decompress_chunk_capped(stream, data, max_bytes) do
      {:ok, decompressed, stream} ->
        case streaming_decompress_finish(stream) do
          :ok -> {:ok, decompressed}
          {:error, reason} -> {:unfinished, reason, byte_size(decompressed)}
        end

      {:capped, _prefix, stream} ->
        _ = streaming_decompress_finish(stream)
        {:error, :decompressed_too_large}

      {:error, reason} ->
        _ = streaming_decompress_finish(stream)
        {:error, reason}
    end
  end

  # A deflate body that failed as the format its first two bytes named is
  # decoded again as the other: raw deflate can start with two bytes that
  # pass as a zlib header. Only failures pay for it, capped like the first;
  # when the other fails too, the first failure is the one reported.
  defp retry_other_deflate({:ok, _} = ok, _data, _encoding, _max_bytes), do: ok

  defp retry_other_deflate({:error, :decompressed_too_large} = too_large, _, _, _),
    do: too_large

  defp retry_other_deflate(failure, data, "deflate", max_bytes) do
    window = if zlib_header?(data), do: -15, else: 15
    z = :zlib.open()
    :zlib.inflateInit(z, window, :error)

    case capped_run({:deflate, z}, data, max_bytes) do
      {:ok, decompressed} ->
        Logger.debug(
          "[Compression] deflate body of #{byte_size(data)} B decoded as " <>
            "#{if window == 15, do: "zlib", else: "raw deflate"} after failing as the other"
        )

        {:ok, decompressed}

      {:error, :decompressed_too_large} = too_large ->
        too_large

      _failed ->
        failure
    end
  end

  defp retry_other_deflate(failure, _data, _encoding, _max_bytes), do: failure

  # Zero bytes after the last gzip member are padding, not data: tape
  # writers and bsdtar writing to a pipe pad to a block size, and GNU gzip,
  # Python and Node decode such a file. They carry no content, so dropping
  # them loses nothing. The streaming decoder cannot tell them from garbage
  # — OTP's zlib does not say how much input is left when a member ends —
  # so a body that failed is retried here, whole, cut where its trailing
  # zero run starts and at each of the next 8 bytes: the member's CRC32 and
  # size trailer can end in zero bytes itself. zlib checks that trailer, so
  # a cut succeeds only on complete members followed by nothing but zeros.
  # Only failures pay for the retries, and each is capped like the first.
  defp retry_without_zero_padding({:ok, _} = ok, _data, _encoding, _max_bytes), do: ok

  defp retry_without_zero_padding({:error, :decompressed_too_large} = too_large, _, _, _),
    do: too_large

  defp retry_without_zero_padding(failure, data, encoding, max_bytes)
       when encoding in ["gzip", "x-gzip"] do
    run_start = byte_size(data) - trailing_zero_count(data, byte_size(data))

    if run_start in [0, byte_size(data)] do
      failure
    else
      Enum.find_value(run_start..min(run_start + 8, byte_size(data) - 1), failure, fn cut ->
        case capped_decode(binary_part(data, 0, cut), encoding, max_bytes) do
          {:ok, decompressed} ->
            Logger.debug(
              "[Compression] #{encoding} body of #{byte_size(data)} B ends in " <>
                "#{byte_size(data) - cut} B of zero padding; decoded without it"
            )

            {:ok, decompressed}

          {:error, :decompressed_too_large} = too_large ->
            too_large

          _failed ->
            nil
        end
      end)
    end
  end

  defp retry_without_zero_padding(failure, _data, _encoding, _max_bytes), do: failure

  defp trailing_zero_count(data, size) when size > 0 and binary_part(data, size - 1, 1) == <<0>>,
    do: trailing_zero_count(data, size - 1)

  defp trailing_zero_count(data, size), do: byte_size(data) - size

  defp report_unfinished({:unfinished, reason, decoded_bytes}, data, encoding) do
    Logger.warning(
      "[Compression] #{encoding} body of #{byte_size(data)} B does not finish its stream " <>
        "(#{inspect(reason)}); discarding the #{decoded_bytes} B decoded before it ended"
    )

    {:error, reason}
  end

  defp report_unfinished(result, _data, _encoding), do: result

  # =============================================================================
  # Streaming Compression
  # =============================================================================

  @doc """
  Starts a streaming compressor for `encoding` (gzip, deflate, br, zstd),
  for a body read a chunk at a time and written out as it is compressed,
  never whole in memory. Feed it with `streaming_compress_chunk/2` and end
  it with `streaming_compress_finish/1`; the output pieces, in order, are
  what `compress/3` gives for the same bytes, as a decoder reads it (the
  bytes themselves can differ: zstd flushes at every chunk).

  Options are `compress/3`'s (`:brotli_quality`, `:zstd_level`) and
  `:size_hint`, the input's total size, which the brotli encoder sizes its
  window by. A brotli stream is decoded as it is written and its length
  and CRC-32 compared with the input's at the end, as `compress/3` checks
  the whole output (the encoder's lost-tail bug, `@brotli_encode_slice`).
  """
  @spec streaming_compress_init(encoding(), keyword()) :: {:ok, term()} | {:error, term()}
  def streaming_compress_init(encoding, opts \\ []) do
    case normalize_encoding(encoding) do
      coding when coding in ["gzip", "x-gzip"] -> zlib_compress_stream(:gzip, 31)
      "deflate" -> zlib_compress_stream(:deflate, 15)
      "br" -> brotli_compress_stream(opts)
      "zstd" -> zstd_compress_stream(opts)
      "identity" -> {:error, :identity_no_compression}
      _ -> {:error, :unsupported_encoding}
    end
  end

  defp zlib_compress_stream(kind, window_bits) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, :default, :deflated, window_bits, 8, :default)
    {:ok, {kind, z}}
  end

  defp brotli_compress_stream(opts) do
    encoder_opts =
      case Keyword.get(opts, :brotli_quality) do
        quality when is_integer(quality) and quality in 0..11 -> %{quality: quality}
        _ -> %{}
      end

    encoder_opts =
      case Keyword.get(opts, :size_hint) do
        size when is_integer(size) and size > 0 -> Map.put(encoder_opts, :size_hint, size)
        _ -> encoder_opts
      end

    {:ok, check} = init_brotli_decompress_stream()

    {:ok,
     {:brotli_encode, :brotli_encoder.new(encoder_opts),
      %{
        check: check,
        in_crc: :erlang.crc32(<<>>),
        in_size: 0,
        out_crc: :erlang.crc32(<<>>),
        out_size: 0
      }}}
  end

  defp zstd_compress_stream(opts) do
    level =
      case Keyword.get(opts, :zstd_level) do
        level when is_integer(level) -> level
        _ -> 1
      end

    with ctx when is_reference(ctx) <- :ezstd.create_compression_context(@zstd_out_buffer),
         :ok <- :ezstd.set_compression_parameter(ctx, :zstd_c_compression_level, level) do
      {:ok, {:zstd_encode, ctx}}
    else
      error ->
        Logger.error("[Compression] zstd compression context failed: #{inspect(error)}")
        {:error, {:zstd_error, error}}
    end
  end

  @doc """
  Compresses `data`, the next piece of the input: `{:ok, iodata, stream}`
  with whatever output the compressor gives for it now (often nothing),
  or `{:error, reason}`, the stream then spent.
  """
  @spec streaming_compress_chunk(term(), binary()) :: {:ok, iodata(), term()} | {:error, term()}
  def streaming_compress_chunk(stream, <<>>), do: {:ok, [], stream}

  def streaming_compress_chunk({kind, z} = stream, data) when kind in [:gzip, :deflate] do
    {:ok, :zlib.deflate(z, data, :none), stream}
  rescue
    e ->
      :zlib.close(z)
      Logger.error("[Compression] #{kind} compress chunk failed: #{inspect(e)}")
      {:error, {:deflate_error, e}}
  end

  def streaming_compress_chunk({:brotli_encode, encoder, sums}, data) do
    sums = %{
      sums
      | in_crc: :erlang.crc32(sums.in_crc, data),
        in_size: sums.in_size + byte_size(data)
    }

    with {:ok, out} <- brotli_encode_slices(encoder, data, []),
         {:ok, sums} <- brotli_check(sums, out) do
      {:ok, out, {:brotli_encode, encoder, sums}}
    else
      {:error, reason} -> brotli_stream_failed(sums.in_size, reason)
    end
  end

  def streaming_compress_chunk({:zstd_encode, ctx} = stream, data) do
    case :ezstd.compress_streaming(ctx, data) do
      {:error, reason} ->
        Logger.error("[Compression] zstd compress chunk failed: #{inspect(reason)}")
        {:error, {:zstd_error, reason}}

      out ->
        {:ok, out, stream}
    end
  end

  @doc """
  Ends a streaming compressor: `{:ok, iodata}`, the rest of the output,
  or `{:error, reason}`. The stream is spent either way.
  """
  @spec streaming_compress_finish(term()) :: {:ok, iodata()} | {:error, term()}
  def streaming_compress_finish({kind, z}) when kind in [:gzip, :deflate] do
    out = :zlib.deflate(z, <<>>, :finish)
    :zlib.deflateEnd(z)
    {:ok, out}
  rescue
    e ->
      Logger.error("[Compression] #{kind} compress finish failed: #{inspect(e)}")
      {:error, {:deflate_error, e}}
  after
    :zlib.close(z)
  end

  def streaming_compress_finish({:brotli_encode, encoder, sums}) do
    with {:ok, out} <- brotli_encode_finish(encoder, []),
         {:ok, sums} <- brotli_check(sums, out),
         :ok <- brotli_check_end(sums) do
      {:ok, out}
    else
      {:error, reason} -> brotli_stream_failed(sums.in_size, reason)
    end
  end

  def streaming_compress_finish({:zstd_encode, ctx}) do
    case :ezstd.compress_streaming_end(ctx, <<>>) do
      {:error, reason} ->
        Logger.error("[Compression] zstd compress finish failed: #{inspect(reason)}")
        {:error, {:zstd_error, reason}}

      out ->
        {:ok, out}
    end
  end

  @doc """
  Gives up a streaming compressor that will not be finished: a zlib
  stream is closed now rather than at garbage collection. The brotli and
  zstd states hold NIF resources only, which the collector frees. Safe on
  a stream a failed chunk already closed.
  """
  @spec streaming_compress_abort(term()) :: :ok
  def streaming_compress_abort({kind, z}) when kind in [:gzip, :deflate] do
    :zlib.close(z)
    :ok
  rescue
    # Closed already (a failed chunk closes its stream): `:not_initialized`.
    ErlangError -> :ok
  end

  def streaming_compress_abort(_stream), do: :ok

  # The output decoded as it is written, its length and CRC-32 kept for
  # the comparison at the end (`verify_brotli/2`, streamed).
  defp brotli_check(sums, out) do
    case streaming_decompress_chunk(sums.check, IO.iodata_to_binary(out)) do
      {:ok, decoded, check} ->
        {:ok,
         %{
           sums
           | check: check,
             out_crc: :erlang.crc32(sums.out_crc, decoded),
             out_size: sums.out_size + byte_size(decoded)
         }}

      {:error, reason} ->
        {:error, {:round_trip_failed, reason}}
    end
  end

  defp brotli_check_end(sums) do
    case streaming_decompress_finish(sums.check) do
      :ok when sums.out_size == sums.in_size and sums.out_crc == sums.in_crc -> :ok
      :ok -> {:error, {:round_trip_mismatch, sums.in_size, sums.out_size}}
      {:error, reason} -> {:error, {:round_trip_failed, reason}}
    end
  end

  defp brotli_stream_failed(size, reason) do
    Logger.error(
      "[Compression] brotli streaming compress of #{size} B failed: #{inspect(reason)}"
    )

    {:error, {:brotli_error, reason}}
  end

  # =============================================================================
  # Streaming Decompression
  # =============================================================================

  @doc """
  Initializes a streaming decompression context for the given encoding.

  Returns `{:ok, stream_state}` or `{:error, reason}`.
  """
  @spec streaming_decompress_init(encoding()) :: {:ok, term()} | {:error, term()}
  def streaming_decompress_init(encoding) do
    case normalize_encoding(encoding) do
      "gzip" -> init_gzip_decompress_stream()
      "x-gzip" -> init_gzip_decompress_stream()
      "deflate" -> init_deflate_decompress_stream()
      "br" -> init_brotli_decompress_stream()
      "zstd" -> init_zstd_decompress_stream()
      "identity" -> {:ok, {:identity, nil}}
      _ -> {:error, :unsupported_encoding}
    end
  end

  # The third argument of `:zlib.inflateInit/3` says what follows the end of
  # a stream; it is undocumented but it is how `:zlib.gunzip/1` reads a body.
  # The default, `:cut`, silently drops everything after the first stream.
  #
  # gzip: `:reset` starts a new member there, since a gzip body may be
  # several members (RFC 1952 §2.2). Bytes that do not start one raise
  # `data_error`, and a member cut short fails `inflateEnd/1`.
  defp init_gzip_decompress_stream do
    z = :zlib.open()
    # windowBits = 31 enables gzip format (16 + 15)
    :zlib.inflateInit(z, 31, :reset)
    {:ok, {:gzip, z}}
  end

  # deflate: HTTP's `deflate` is the zlib format (RFC 1950), but some
  # servers send raw deflate (RFC 1951) under that name. The first two bytes
  # tell them apart, so the window is chosen once they have arrived
  # (`{:deflate_head, z, buffered}` until then). Either is one stream, so
  # `:error` refuses any byte after it rather than drop it.
  defp init_deflate_decompress_stream do
    {:ok, {:deflate_head, :zlib.open(), <<>>}}
  end

  defp start_deflate(z, head),
    do: :zlib.inflateInit(z, if(zlib_header?(head), do: 15, else: -15), :error)

  # A zlib header (RFC 1950 §2.2): method 8, and the two bytes a multiple
  # of 31.
  defp zlib_header?(<<cmf, flg, _rest::binary>>),
    do: Bitwise.band(cmf, 0x0F) == 8 and rem(cmf * 256 + flg, 31) == 0

  defp zlib_header?(_data), do: false

  defp init_brotli_decompress_stream do
    {:ok, {:brotli, :brotli_decoder.new()}}
  rescue
    e -> {:error, {:brotli_context_error, e}}
  end

  defp init_zstd_decompress_stream do
    ctx = :ezstd.create_decompression_context(@zstd_decompress_buf_size)
    {:ok, {:zstd, %{ctx: ctx, frames: ZstdFrames.new()}}}
  rescue
    e -> {:error, {:zstd_context_error, e}}
  end

  @doc """
  Decompresses a chunk of data in a streaming context.

  Returns `{:ok, decompressed_chunk, updated_stream}` or `{:error, reason}`.
  """
  @spec streaming_decompress_chunk(term(), binary()) :: {:ok, binary(), term()} | {:error, term()}
  def streaming_decompress_chunk({:identity, nil}, data) do
    {:ok, data, {:identity, nil}}
  end

  def streaming_decompress_chunk({:deflate_head, z, buffered}, data) do
    case buffered <> data do
      head when byte_size(head) < 2 ->
        {:ok, <<>>, {:deflate_head, z, head}}

      head ->
        start_deflate(z, head)
        streaming_decompress_chunk({:deflate, z}, head)
    end
  end

  def streaming_decompress_chunk({encoding, z}, data) when encoding in [:gzip, :deflate] do
    decompressed = :zlib.inflate(z, data)
    {:ok, IO.iodata_to_binary(decompressed), {encoding, z}}
  rescue
    e -> {:error, {:decompress_chunk_error, e}}
  end

  # No output budget: everything the chunk decodes to is returned. Traffic
  # is decoded through `streaming_decompress_chunk_capped/3` instead.
  def streaming_decompress_chunk({:brotli, _decoder} = stream, data),
    do: decompress_slice(stream, data, :infinity)

  def streaming_decompress_chunk({:zstd, %{ctx: _, frames: _}} = stream, data),
    do: decompress_slice(stream, data, :infinity)

  def streaming_decompress_chunk(_, _data) do
    {:error, :invalid_stream_state}
  end

  # One slice through a decoder that stops once it has produced more than
  # `budget` bytes: `{:capped, prefix, stream}` when it stopped with input
  # still to decode, `{:ok, decoded, stream}` when the slice was consumed.
  defp decompress_slice({:brotli, decoder} = stream, data, budget) do
    case brotli_decompress(decoder, data, budget) do
      {status, decompressed} when status in [:ok, :capped] ->
        {status, IO.iodata_to_binary(decompressed), stream}

      {:error, reason} ->
        Logger.warning("[Compression] brotli decompress_chunk error: #{inspect(reason)}")
        {:error, {:brotli_error, reason}}
    end
  rescue
    e ->
      Logger.warning("[Compression] brotli decompress_chunk error: #{inspect(e)}")
      {:error, {:brotli_chunk_error, e}}
  end

  defp decompress_slice({:zstd, %{ctx: ctx, frames: frames} = zstd}, data, budget) do
    with {:ok, segments, frames} <- ZstdFrames.split(frames, data),
         {status, decompressed} when status in [:ok, :capped] <-
           zstd_decompress_frames(ctx, segments, [], 0, budget) do
      {status, IO.iodata_to_binary(decompressed), {:zstd, %{zstd | frames: frames}}}
    else
      {:error, reason} ->
        Logger.warning("[Compression] zstd decompress_chunk error: #{inspect(reason)}")
        {:error, {:zstd_error, reason}}
    end
  rescue
    e ->
      Logger.warning("[Compression] zstd decompress_chunk error: #{inspect(e)}")
      {:error, {:zstd_chunk_error, e}}
  end

  defp decompress_slice(stream, data, _budget), do: streaming_decompress_chunk(stream, data)

  defp within_budget(out, size, budget),
    do: if(over_budget?(size, budget), do: {:capped, out, size}, else: :within_budget)

  defp over_budget?(_size, :infinity), do: false
  defp over_budget?(size, budget), do: size > budget

  # A brotli body is one stream (RFC 7932), and the NIF answers `:ok` when it
  # ends without saying whether input was left over. The stream ends inside
  # its final byte — the last meta-block is padded to a byte boundary — so
  # each chunk's last byte goes in a call of its own: a stream that ends
  # before it had bytes after its end. The price is one extra NIF call per
  # chunk, paid deliberately.
  defp brotli_decompress(_decoder, <<>>, _budget), do: {:ok, <<>>}

  defp brotli_decompress(decoder, data, budget) do
    if :brotli_decoder.is_finished(decoder) do
      {:error, :trailing_data}
    else
      head_size = byte_size(data) - 1
      <<head::binary-size(^head_size), last::binary>> = data

      with {:more, head_out, size} <- brotli_stream(decoder, head, [], 0, budget),
           :within_budget <- within_budget(head_out, size, budget),
           {status, out, _size} when status in [:ok, :more] <-
             brotli_stream(decoder, last, head_out, size, budget) do
        {:ok, out}
      else
        {:ok, _head_out, _size} -> {:error, :trailing_data}
        {:capped, out, _size} -> {:capped, out}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # `:brotli_decoder.stream/2` loops until its input is consumed and returns
  # all of the output, however much that is, so the steps are driven here.
  # The decoder is given no output buffer: a step runs until its window is
  # full, hands that over through `decoder_take_output/1` and says how much
  # input is left. A window is 16 MiB at most (RFC 7932 §9.1), which is how
  # far past `budget` a decode can get before this stops asking.
  defp brotli_stream(decoder, data, acc, size, budget) do
    result = :brotli_nif.decoder_decompress_stream(decoder, data)
    {acc, size} = brotli_take_output(decoder, acc, size)

    case result do
      :ok ->
        {:ok, acc, size}

      {:more_input, _left} ->
        {:more, acc, size}

      {:more_output, left} ->
        if over_budget?(size, budget) do
          {:capped, acc, size}
        else
          rest = binary_part(data, byte_size(data) - left, left)
          brotli_stream(decoder, rest, acc, size, budget)
        end

      :error ->
        {:error, :invalid_data}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp brotli_take_output(decoder, acc, size) do
    case :brotli_nif.decoder_take_output(decoder) do
      <<>> -> {acc, size}
      out -> brotli_take_output(decoder, [acc | out], size + byte_size(out))
    end
  end

  # One segment per frame from `ZstdFrames.split/2`: once libzstd finishes a
  # frame the NIF returns and drops the rest of its input, so two frames in
  # one call lose the second.
  defp zstd_decompress_frames(_ctx, [], acc, _size, _budget), do: {:ok, acc}

  defp zstd_decompress_frames(ctx, [segment | rest], acc, size, budget) do
    if over_budget?(size, budget) do
      {:capped, acc}
    else
      case zstd_decompress_segment(ctx, segment, 0, acc, size, budget) do
        {:ok, acc, size} -> zstd_decompress_frames(ctx, rest, acc, size, budget)
        capped_or_error -> capped_or_error
      end
    end
  end

  # `:ezstd.decompress_streaming/2` repeats this call up to 1000 times and
  # returns everything, 128 MB for one segment, so the loop lives here and
  # stops at `budget`. The NIF fills the context's buffer per call and says
  # where in the segment it stopped.
  defp zstd_decompress_segment(ctx, segment, offset, acc, size, budget) do
    case :ezstd_nif.decompress_streaming_chunk(ctx, segment, offset) do
      {:ok, out} ->
        {:ok, [acc | out], size + byte_size(out)}

      {:continue, out, next_offset} ->
        size = size + byte_size(out)

        if over_budget?(size, budget) do
          {:capped, [acc | out]}
        else
          zstd_decompress_segment(ctx, segment, next_offset, [acc | out], size, budget)
        end

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_result, other}}
    end
  end

  @doc """
  Bounded variant of `streaming_decompress_chunk/2`, for every decode of
  traffic: a single wire chunk can legally inflate ~1000× as gzip and far
  more as brotli or zstd, and the unbounded variant materializes all of that
  output in one call.

  Feeds `data` through the stream in #{@capped_decompress_slice}-byte input
  slices and stops once more than `max_bytes` of decoded output has
  accumulated for THIS call, returning `{:capped, decoded_prefix, stream}`.
  The prefix overshoots `max_bytes` by at most:

    * gzip, deflate — one slice's inflation, about 16 MiB;
    * br — one decoder window, 16 MiB at most and whatever the stream
      declares otherwise (4 MiB from the common encoders);
    * zstd — one decoder buffer, #{@zstd_decompress_buf_size} bytes.

  The caller owns the stream on every return, including `{:error, _}` —
  typically it calls `streaming_decompress_finish/1` on the non-`:ok` shapes.
  A `:capped` stream stopped with input undecoded: it can be finished, not
  fed again.
  """
  @spec streaming_decompress_chunk_capped(term(), binary(), pos_integer()) ::
          {:ok, binary(), term()} | {:capped, binary(), term()} | {:error, term()}
  def streaming_decompress_chunk_capped(stream, data, max_bytes)
      when is_binary(data) and is_integer(max_bytes) and max_bytes > 0 do
    capped_chunk_loop(stream, data, [], 0, max_bytes)
  end

  defp capped_chunk_loop(stream, <<>>, acc, _size, _max_bytes),
    do: {:ok, IO.iodata_to_binary(acc), stream}

  defp capped_chunk_loop(stream, data, acc, size, max_bytes) do
    slice = min(byte_size(data), @capped_decompress_slice)
    <<chunk::binary-size(^slice), rest::binary>> = data

    case decompress_slice(stream, chunk, max_bytes - size) do
      {:ok, out, stream} ->
        new_size = size + byte_size(out)

        if new_size > max_bytes do
          {:capped, IO.iodata_to_binary([acc, out]), stream}
        else
          capped_chunk_loop(stream, rest, [acc, out], new_size, max_bytes)
        end

      {:capped, out, stream} ->
        {:capped, IO.iodata_to_binary([acc, out]), stream}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Finishes a streaming decompression context.

  Returns `:ok` when the input fed so far reached the end of its compressed
  stream, `{:error, :incomplete_stream}` when it stopped before that — a
  truncated body, whose decoded output is only a prefix — or
  `{:error, reason}` for any other failure. The context is released either
  way.
  """
  @spec streaming_decompress_finish(term()) :: :ok | {:error, term()}
  def streaming_decompress_finish({:identity, nil}) do
    :ok
  end

  # A deflate stream that never got its first two bytes has no end either.
  def streaming_decompress_finish({:deflate_head, z, _buffered}) do
    :zlib.close(z)
    {:error, :incomplete_stream}
  end

  # `inflateEnd/1` raises `data_error` when no end of stream was found.
  def streaming_decompress_finish({encoding, z}) when encoding in [:gzip, :deflate] do
    :zlib.inflateEnd(z)
    :ok
  rescue
    e ->
      case e do
        %ErlangError{original: :data_error} -> {:error, :incomplete_stream}
        _ -> {:error, {:decompress_finish_error, e}}
      end
  after
    :zlib.close(z)
  end

  # NIF resources are garbage-collected when the reference is dropped
  def streaming_decompress_finish({:brotli, decoder}) do
    if :brotli_decoder.is_finished(decoder), do: :ok, else: {:error, :incomplete_stream}
  end

  def streaming_decompress_finish({:zstd, %{frames: frames}}) do
    if ZstdFrames.complete?(frames), do: :ok, else: {:error, :incomplete_stream}
  end

  def streaming_decompress_finish(_) do
    {:error, :invalid_stream_state}
  end

  # =============================================================================
  # Helpers
  # =============================================================================

  @doc """
  Normalizes Content-Encoding header value to a canonical form.
  Handles case insensitivity and whitespace.
  """
  @spec normalize_encoding(String.t() | nil) :: String.t()
  def normalize_encoding(nil), do: "identity"
  def normalize_encoding(""), do: "identity"

  def normalize_encoding(encoding) when is_binary(encoding) do
    encoding
    |> String.trim()
    |> String.downcase()
  end
end
