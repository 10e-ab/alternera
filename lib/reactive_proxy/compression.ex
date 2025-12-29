defmodule ReactiveProxy.Compression do
  @moduledoc """
  Handles HTTP content compression and decompression.

  Supports the following encodings:
  - gzip / x-gzip
  - deflate
  - br (Brotli)
  - identity (passthrough)

  Used to:
  1. Decompress response bodies for storage/inspection
  2. Recompress bodies before sending to clients
  """

  require Logger

  @type encoding :: String.t()
  @type compress_result :: {:ok, binary()} | {:error, term()}
  @type decompress_result :: {:ok, binary()} | {:error, term()}

  @supported_encodings ["gzip", "x-gzip", "deflate", "br"]

  @doc """
  Returns list of supported compression encodings.
  """
  @spec supported_encodings() :: [String.t()]
  def supported_encodings, do: @supported_encodings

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
  """
  @spec compress(binary(), encoding()) :: compress_result()
  def compress(data, encoding) when is_binary(data) do
    do_compress(data, normalize_encoding(encoding))
  end

  def compress(data, encoding) when is_list(data) do
    compress(IO.iodata_to_binary(data), encoding)
  end

  defp do_compress(data, "gzip"), do: {:ok, :zlib.gzip(data)}
  defp do_compress(data, "x-gzip"), do: {:ok, :zlib.gzip(data)}
  defp do_compress(data, "deflate"), do: compress_deflate(data)
  defp do_compress(data, "br"), do: compress_brotli(data)
  defp do_compress(_data, "identity"), do: {:error, :identity_no_compression}
  defp do_compress(_data, _encoding), do: {:error, :unsupported_encoding}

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

  defp compress_brotli(data) do
    case :brotli.encode(data) do
      {:ok, compressed} -> {:ok, IO.iodata_to_binary(compressed)}
      :error -> {:error, :brotli_compression_failed}
      {:error, reason} -> {:error, {:brotli_error, reason}}
    end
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
  defp do_decompress(data, "identity"), do: {:ok, data}
  defp do_decompress(_data, _encoding), do: {:error, :unsupported_encoding}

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
      "br" -> {:error, :brotli_streaming_not_supported}
      "identity" -> {:ok, {:identity, nil}}
      _ -> {:error, :unsupported_encoding}
    end
  end

  defp init_gzip_decompress_stream do
    z = :zlib.open()
    # windowBits = 31 enables gzip format (16 + 15)
    :zlib.inflateInit(z, 31)
    {:ok, {:gzip, z}}
  end

  defp init_deflate_decompress_stream do
    z = :zlib.open()
    :zlib.inflateInit(z)
    {:ok, {:deflate, z}}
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

  def streaming_decompress_chunk(_, _data) do
    {:error, :invalid_stream_state}
  end

  @doc """
  Finishes a streaming decompression context.

  Returns `:ok` or `{:error, reason}`.
  """
  @spec streaming_decompress_finish(term()) :: :ok | {:error, term()}
  def streaming_decompress_finish({:identity, nil}) do
    :ok
  end

  def streaming_decompress_finish({encoding, z}) when encoding in [:gzip, :deflate] do
    :zlib.inflateEnd(z)
    :zlib.close(z)
    :ok
  rescue
    e -> {:error, {:decompress_finish_error, e}}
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
