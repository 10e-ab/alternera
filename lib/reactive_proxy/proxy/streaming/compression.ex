defmodule ReactiveProxy.Proxy.Streaming.Compression do
  @moduledoc """
  Streaming compression decoders for the inspection buffer (T038).

  Wraps `ReactiveProxy.Compression`'s incremental decompress API with the
  shape required by `contracts/inspection-buffer.md`:

      init(encoding) :: {:ok, state} | {:error, :unsupported}
      feed(state, chunk) :: {:ok, decoded_chunk, state} | {:error, term}
      finish(state) :: :ok | {:error, term}

  Encodings are atoms — `:identity`, `:gzip`, `:deflate`, `:br`, `:zstd`.
  Anything else returns `{:error, :unsupported}` from `init/1`.

  The underlying `ReactiveProxy.Compression` already supports streaming
  decompression for these encodings; this module just normalizes the
  argument shape and the error vocabulary.
  """

  alias ReactiveProxy.Compression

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
  Feed a chunk through the decompressor. Returns the decoded bytes plus
  the next state.

  An empty chunk is a valid no-op — useful when the encoding is `:identity`
  and the caller is looping over chunks of the same size.
  """
  @spec feed(state(), binary()) :: {:ok, binary(), state()} | {:error, term()}
  def feed(state, <<>>), do: {:ok, <<>>, state}

  def feed(state, chunk) when is_binary(chunk) do
    Compression.streaming_decompress_chunk(state, chunk)
  end

  @doc """
  Finalize the decompressor and release any underlying resources.
  """
  @spec finish(state()) :: :ok | {:error, term()}
  def finish(state), do: Compression.streaming_decompress_finish(state)

  @doc """
  Return the list of supported encodings.
  """
  @spec supported_encodings() :: [encoding()]
  def supported_encodings, do: @supported
end
