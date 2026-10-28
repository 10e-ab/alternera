defmodule AlterneraProxy.Proxy.Streaming.Compression do
  @moduledoc """
  Streaming compression decoders for the inspection buffer (T038).

  Wraps `AlterneraProxy.Compression`'s incremental decompress API with the
  shape required by `contracts/inspection-buffer.md`:

      init(encoding) :: {:ok, state} | {:error, :unsupported}
      feed(state, chunk, max_bytes) ::
        {:ok, decoded_chunk, state} | {:capped, decoded_prefix, state} | {:error, term}
      finish(state) :: :ok | {:error, term}

  Encodings are atoms — `:identity`, `:gzip`, `:deflate`, `:br`, `:zstd`.
  Anything else returns `{:error, :unsupported}` from `init/1`.

  The underlying `AlterneraProxy.Compression` already supports streaming
  decompression for these encodings; this module just normalizes the
  argument shape and the error vocabulary.
  """

  alias AlterneraProxy.Compression

  @type encoding :: :identity | :gzip | :deflate | :br | :zstd
  @type state :: term()

  @supported [:identity, :gzip, :deflate, :br, :zstd]

  @doc """
  Initialize a streaming decompressor for `encoding`.

  Returns `{:ok, state}` for supported encodings, `{:error, :unsupported}`
  otherwise.
  """
  @spec init(encoding()) :: {:ok, state()} | {:error, :unsupported}
  def init(encoding) when encoding in @supported do
    case Compression.streaming_decompress_init(to_string(encoding)) do
      {:ok, state} -> {:ok, state}
      {:error, _reason} -> {:error, :unsupported}
    end
  end

  def init(_encoding), do: {:error, :unsupported}

  @doc """
  Feed a chunk through the decompressor, decoding no more than about
  `max_bytes` of output. Returns the decoded bytes plus the next state, or
  `{:capped, decoded_prefix, state}` when the decoder stopped at the
  ceiling with input left — see
  `AlterneraProxy.Compression.streaming_decompress_chunk_capped/3` for how
  far past `max_bytes` the prefix can reach. A capped state can only be
  finished.

  An empty chunk is a valid no-op — useful when the encoding is `:identity`
  and the caller is looping over chunks of the same size.
  """
  @spec feed(state(), binary(), pos_integer()) ::
          {:ok, binary(), state()} | {:capped, binary(), state()} | {:error, term()}
  def feed(state, <<>>, _max_bytes), do: {:ok, <<>>, state}

  def feed(state, chunk, max_bytes) when is_binary(chunk) do
    Compression.streaming_decompress_chunk_capped(state, chunk, max_bytes)
  end

  @doc """
  Finalize the decompressor and release any underlying resources.
  """
  @spec finish(state()) :: :ok | {:error, term()}
  def finish(state), do: Compression.streaming_decompress_finish(state)
end
