defmodule ReactiveProxy.Compression do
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

  alias ReactiveProxy.Compression.ZstdFrames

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

  # Output buffer per NIF call for ezstd streaming decompression.
  # The NIF iterates internally if a chunk decompresses to more than this,
  # so this is a performance tuning value, not a correctness limit. 128 KB.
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

      iex> ReactiveProxy.Compression.accepted?("gzip, deflate, br", "gzip")
      true
      iex> ReactiveProxy.Compression.accepted?("br;q=1.0, gzip;q=0", "gzip")
      false
      iex> ReactiveProxy.Compression.accepted?("*", "zstd")
      true
      iex> ReactiveProxy.Compression.accepted?(nil, "gzip")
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

      iex> ReactiveProxy.Compression.negotiate("gzip, deflate, br", ["gzip", "br", "zstd", "deflate"])
      "gzip"
      iex> ReactiveProxy.Compression.negotiate("gzip;q=0.5, br", ["gzip", "br", "zstd", "deflate"])
      "br"
      iex> ReactiveProxy.Compression.negotiate("*, gzip;q=0", ["gzip", "br"])
      "br"
      iex> ReactiveProxy.Compression.negotiate("identity", ["gzip", "br"])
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

      iex> ReactiveProxy.Compression.canonical_coding(" X-Gzip ")
      "gzip"
      iex> ReactiveProxy.Compression.canonical_coding("BR")
      "br"
      iex> ReactiveProxy.Compression.canonical_coding(nil)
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
  Returns list of supported compression encodings.
  """
  @spec supported_encodings() :: [String.t()]
  def supported_encodings, do: @supported_encodings

  @doc """
  The codings a mock's body can be re-compressed with at serve time, in the
  order `negotiate/2` should be offered them (see `@serve_time_encodings`).

  ## Examples

      iex> ReactiveProxy.Compression.serve_time_encodings()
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

      iex> {:ok, compressed} = ReactiveProxy.Compression.compress("hello world", "gzip")
      iex> is_binary(compressed)
      true

      iex> ReactiveProxy.Compression.compress("hello", "unknown")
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

  defp compress_brotli(data, opts) do
    encoder_opts =
      case Keyword.get(opts, :brotli_quality) do
        quality when is_integer(quality) and quality in 0..11 -> %{quality: quality}
        _ -> %{}
      end

    case :brotli.encode(data, encoder_opts) do
      {:ok, compressed} -> {:ok, IO.iodata_to_binary(compressed)}
      :error -> {:error, :brotli_compression_failed}
      {:error, reason} -> {:error, {:brotli_error, reason}}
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

  # =============================================================================
  # Decompression
  # =============================================================================

  @doc """
  Decompresses a binary using the specified encoding.

  ## Examples

      iex> compressed = :zlib.gzip("hello world")
      iex> ReactiveProxy.Compression.decompress(compressed, "gzip")
      {:ok, "hello world"}
  """
  @spec decompress(binary(), encoding()) :: decompress_result()
  def decompress(data, encoding) when is_binary(data) do
    do_decompress(data, normalize_encoding(encoding))
  end

  defp do_decompress(data, "gzip"), do: safe_gunzip(data)
  defp do_decompress(data, "x-gzip"), do: safe_gunzip(data)
  defp do_decompress(data, "deflate"), do: decompress_deflate(data)
  defp do_decompress(data, "br"), do: decompress_brotli(data)
  defp do_decompress(data, "zstd"), do: decompress_zstd(data)
  defp do_decompress(data, "identity"), do: {:ok, data}
  defp do_decompress(_data, _encoding), do: {:error, :unsupported_encoding}

  # Input slice size for capped decompression. Small slices keep the
  # per-call transient output bounded (worst case ≈ slice × max deflate
  # ratio) — same trade the InspectionBuffer's incremental decode makes.
  @capped_decompress_slice 16 * 1024

  @doc """
  Decompress with an output-size ceiling — the bomb-safe variant of
  `decompress/2` for the storage/recording path
  (docs/WS_RECORDER_DROP_RETHINK.md audit): a 64 KB gzip bomb can legally
  inflate to gigabytes, and `decompress/2` would materialize all of it.

  Feeds the input through the streaming decompressor in
  #{@capped_decompress_slice}-byte slices and aborts with
  `{:error, :decompressed_too_large}` once the output exceeds `max_bytes`.
  Peak memory ≈ `max_bytes` + one slice's inflation.

  Input that stops before the end of its compressed stream — a truncated
  body — is `{:error, :incomplete_stream}`, never the part that decoded:
  the callers store, serve and replay the result as the whole body. An
  empty input is `{:ok, ""}` for every coding, since a `HEAD`, `204` or
  `304` response carries a `Content-Encoding` with no body to decode.

  Bytes after the end of the stream are an error too, with one exception:
  a gzip body followed only by zero bytes decodes as if the zeros were not
  there, as GNU gzip reads it.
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
        |> report_unfinished(data, normalized)
    end
  end

  # `{:unfinished, reason, decoded_bytes}` is a stream that failed at finish;
  # `report_unfinished/3` logs it once, whatever the retries did.
  defp capped_decode(data, encoding, max_bytes) do
    with {:ok, stream} <- streaming_decompress_init(encoding) do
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
  end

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

  defp safe_gunzip(data) do
    {:ok, :zlib.gunzip(data)}
  rescue
    e -> {:error, {:gunzip_error, e}}
  end

  defp decompress_deflate(data) do
    z = :zlib.open()

    try do
      :zlib.inflateInit(z)
      decompressed = :zlib.inflate(z, data)
      :zlib.inflateEnd(z)
      {:ok, IO.iodata_to_binary(decompressed)}
    rescue
      e -> {:error, {:inflate_error, e}}
    after
      :zlib.close(z)
    end
  end

  defp decompress_brotli(data) do
    case :brotli.decode(data) do
      {:ok, decompressed} -> {:ok, IO.iodata_to_binary(decompressed)}
      :error -> {:error, :brotli_decompression_failed}
      {:error, reason} -> {:error, {:brotli_error, reason}}
    end
  end

  defp decompress_zstd(data) do
    # ezstd.decompress/1 returns binary on success or {:error, reason} on failure
    # (e.g. {:error, "invalid ZSTD frame"} for corrupt data). It does NOT raise.
    # Note: ezstd.decompress_streaming/2 (used in StreamingBodyCollector) also
    # returns {:error, binary()} on failure — both are consistent.
    case :ezstd.decompress(data) do
      decompressed when is_binary(decompressed) ->
        {:ok, decompressed}

      {:error, reason} ->
        Logger.warning("[Compression] zstd decompress error: #{inspect(reason)}")
        {:error, {:zstd_error, reason}}

      # Defensive catch-all — not reachable in unit tests without NIF mocking
      other ->
        Logger.warning("[Compression] zstd decompress unexpected result: #{inspect(other)}")
        {:error, {:zstd_unexpected_result, other}}
    end
  rescue
    e ->
      Logger.error("[Compression] zstd decompress error: #{inspect(e)}")
      {:error, {:zstd_nif_crash, e}}
  end

  # =============================================================================
  # Streaming Compression
  # =============================================================================

  @doc """
  Initializes a streaming compression context for the given encoding.

  Returns `{:ok, stream_state}` or `{:error, reason}`.

  ## Example

      {:ok, stream} = ReactiveProxy.Compression.streaming_compress_init("gzip")
      {:ok, chunk1, stream} = ReactiveProxy.Compression.streaming_compress_chunk(stream, "hello ")
      {:ok, chunk2, stream} = ReactiveProxy.Compression.streaming_compress_chunk(stream, "world")
      {:ok, final_chunk} = ReactiveProxy.Compression.streaming_compress_finish(stream)
  """
  @spec streaming_compress_init(encoding()) :: {:ok, term()} | {:error, term()}
  def streaming_compress_init(encoding) do
    case normalize_encoding(encoding) do
      "gzip" -> init_gzip_compress_stream()
      "x-gzip" -> init_gzip_compress_stream()
      "deflate" -> init_deflate_compress_stream()
      "br" -> {:error, :brotli_streaming_not_supported}
      "zstd" -> {:error, :zstd_streaming_not_supported}
      "identity" -> {:ok, {:identity, nil}}
      _ -> {:error, :unsupported_encoding}
    end
  end

  defp init_gzip_compress_stream do
    z = :zlib.open()
    # windowBits = 31 enables gzip format (16 + 15)
    :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)
    {:ok, {:gzip, z}}
  end

  defp init_deflate_compress_stream do
    z = :zlib.open()
    :zlib.deflateInit(z)
    {:ok, {:deflate, z}}
  end

  @doc """
  Compresses a chunk of data in a streaming context.

  Returns `{:ok, compressed_chunk, updated_stream}` or `{:error, reason}`.
  The compressed_chunk may be empty if zlib is buffering data.
  """
  @spec streaming_compress_chunk(term(), binary()) :: {:ok, binary(), term()} | {:error, term()}
  def streaming_compress_chunk({:identity, nil}, data) do
    {:ok, data, {:identity, nil}}
  end

  def streaming_compress_chunk({encoding, z}, data) when encoding in [:gzip, :deflate] do
    compressed = :zlib.deflate(z, data, :sync)
    {:ok, IO.iodata_to_binary(compressed), {encoding, z}}
  rescue
    e -> {:error, {:compress_chunk_error, e}}
  end

  def streaming_compress_chunk(_, _data) do
    {:error, :invalid_stream_state}
  end

  @doc """
  Finishes a streaming compression context and returns any remaining compressed data.

  Returns `{:ok, final_chunk}` or `{:error, reason}`.
  """
  @spec streaming_compress_finish(term()) :: {:ok, binary()} | {:error, term()}
  def streaming_compress_finish({:identity, nil}) do
    {:ok, <<>>}
  end

  def streaming_compress_finish({encoding, z}) when encoding in [:gzip, :deflate] do
    final = :zlib.deflate(z, <<>>, :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    {:ok, IO.iodata_to_binary(final)}
  rescue
    e -> {:error, {:compress_finish_error, e}}
  end

  def streaming_compress_finish(_) do
    {:error, :invalid_stream_state}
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

  # deflate: a zlib stream is one stream (RFC 1950), so `:error` refuses any
  # byte after it rather than drop it.
  defp init_deflate_decompress_stream do
    z = :zlib.open()
    :zlib.inflateInit(z, 15, :error)
    {:ok, {:deflate, z}}
  end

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

  def streaming_decompress_chunk({encoding, z}, data) when encoding in [:gzip, :deflate] do
    decompressed = :zlib.inflate(z, data)
    {:ok, IO.iodata_to_binary(decompressed), {encoding, z}}
  rescue
    e -> {:error, {:decompress_chunk_error, e}}
  end

  def streaming_decompress_chunk({:brotli, decoder}, data) do
    case brotli_decompress(decoder, data) do
      {:ok, decompressed} ->
        {:ok, IO.iodata_to_binary(decompressed), {:brotli, decoder}}

      {:error, reason} ->
        Logger.warning("[Compression] brotli decompress_chunk error: #{inspect(reason)}")
        {:error, {:brotli_error, reason}}
    end
  rescue
    e ->
      Logger.warning("[Compression] brotli decompress_chunk error: #{inspect(e)}")
      {:error, {:brotli_chunk_error, e}}
  end

  def streaming_decompress_chunk({:zstd, %{ctx: ctx, frames: frames} = zstd}, data) do
    with {:ok, segments, frames} <- ZstdFrames.split(frames, data),
         {:ok, decompressed} <- zstd_decompress_frames(ctx, segments, []) do
      {:ok, decompressed, {:zstd, %{zstd | frames: frames}}}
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

  def streaming_decompress_chunk(_, _data) do
    {:error, :invalid_stream_state}
  end

  # A brotli body is one stream (RFC 7932), and the NIF answers `:ok` when it
  # ends without saying whether input was left over. The stream ends inside
  # its final byte — the last meta-block is padded to a byte boundary — so
  # each chunk's last byte goes in a call of its own: a stream that ends
  # before it had bytes after its end. The price is one extra NIF call per
  # chunk, paid deliberately.
  defp brotli_decompress(_decoder, <<>>), do: {:ok, <<>>}

  defp brotli_decompress(decoder, data) do
    if :brotli_decoder.is_finished(decoder) do
      {:error, :trailing_data}
    else
      head_size = byte_size(data) - 1
      <<head::binary-size(^head_size), last::binary>> = data

      with {:more, head_out} <- brotli_stream(decoder, head),
           {_ok_or_more, last_out} <- brotli_stream(decoder, last) do
        {:ok, [head_out | last_out]}
      else
        {:ok, _head_out} -> {:error, :trailing_data}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp brotli_stream(decoder, data) do
    case :brotli_decoder.stream(decoder, data) do
      {status, out} when status in [:ok, :more] -> {status, out}
      :error -> {:error, :invalid_data}
      {:error, reason} -> {:error, reason}
    end
  end

  # One call per frame segment from `ZstdFrames.split/2`: once libzstd
  # finishes a frame, `:ezstd.decompress_streaming/2` returns and drops the
  # rest of its input, so two frames in one call lose the second.
  defp zstd_decompress_frames(_ctx, [], acc), do: {:ok, IO.iodata_to_binary(acc)}

  defp zstd_decompress_frames(ctx, [segment | rest], acc) do
    case :ezstd.decompress_streaming(ctx, segment) do
      {:error, reason} -> {:error, reason}
      out when is_list(out) or is_binary(out) -> zstd_decompress_frames(ctx, rest, [acc | out])
      other -> {:error, {:unexpected_result, other}}
    end
  end

  @doc """
  Bounded variant of `streaming_decompress_chunk/2` for capture-time
  decompression: a single wire chunk can legally inflate ~1000× (zip bomb),
  and the unbounded variant materializes all of that output in one call.

  Feeds `data` through the stream in #{@capped_decompress_slice}-byte input
  slices and stops once more than `max_bytes` of decoded output has
  accumulated for THIS call, returning `{:capped, decoded_prefix, stream}` —
  the prefix may overshoot `max_bytes` by up to one slice's inflation. The
  caller owns the stream on every return, including `{:error, _}` — typically
  it calls `streaming_decompress_finish/1` on the non-`:ok` shapes.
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

    case streaming_decompress_chunk(stream, chunk) do
      {:ok, out, stream} ->
        new_size = size + byte_size(out)

        if new_size > max_bytes do
          {:capped, IO.iodata_to_binary([acc, out]), stream}
        else
          capped_chunk_loop(stream, rest, [acc, out], new_size, max_bytes)
        end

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

  @doc """
  Extracts the Content-Encoding value from headers.
  Headers can be a list of tuples or a map.
  """
  @spec get_content_encoding(list() | map()) :: String.t() | nil
  def get_content_encoding(headers) when is_list(headers) do
    headers
    |> Enum.find_value(fn
      {key, value} when is_binary(key) ->
        if String.downcase(key) == "content-encoding", do: value

      _ ->
        nil
    end)
  end

  def get_content_encoding(headers) when is_map(headers) do
    headers
    |> Enum.find_value(fn {key, value} ->
      if String.downcase(to_string(key)) == "content-encoding", do: value
    end)
  end

  def get_content_encoding(_), do: nil
end
