defmodule ReactiveProxy.Proxy.Streaming.H2HpackCodecPair do
  @moduledoc """
  Holds an HPAX decoder + encoder for one hop of the byte-faithful HTTP/2 path
  (e.g. inbound side: decode client HEADERS, encode response HEADERS sent
  toward the client).

  `decode/2` MUST preserve header field order and return names/values in their
  wire byte forms. `encode/2` MUST emit a wire-valid HPACK block whose decode
  produces the input list verbatim — fidelity is at the field layer, not the
  wire HPACK layer (HPAX picks Huffman/static-table/dynamic-table choices).

  Used by `Streaming.H2Codec` (one instance per hop).

  See `specs/022-byte-faithful-http/contracts/internal-modules.md`.
  """

  defstruct [:decoder, :encoder]

  @type t :: %__MODULE__{
          decoder: HPAX.Table.t(),
          encoder: HPAX.Table.t()
        }

  @spec new(pos_integer, pos_integer) :: t()
  def new(decoder_table_size, encoder_table_size)
      when is_integer(decoder_table_size) and decoder_table_size > 0 and
             is_integer(encoder_table_size) and encoder_table_size > 0 do
    %__MODULE__{
      decoder: HPAX.new(decoder_table_size),
      encoder: HPAX.new(encoder_table_size)
    }
  end

  @spec decode(t(), binary()) ::
          {:ok, [{binary(), binary()}], t()} | {:error, term()}
  def decode(%__MODULE__{} = state, header_block) when is_binary(header_block) do
    case HPAX.decode(header_block, state.decoder) do
      {:ok, headers, new_decoder} ->
        {:ok, headers, %{state | decoder: new_decoder}}

      {:error, _} = error ->
        error
    end
  end

  # `HPAX.encode/3` returns `{iodata, encoder}` — it never returns an error
  # tuple (it raises on truly unencodable input rather than returning one), so
  # `encode/2` is total on the `{:ok, ...}` shape. The spec reflects that: a
  # `{:error, _}` clause at a call site would be dead code (and the type
  # checker flags it as such).
  @spec encode(t(), [{binary(), binary()}]) :: {:ok, binary(), t()}
  def encode(%__MODULE__{} = state, headers) when is_list(headers) do
    {iodata, new_encoder} = HPAX.encode(:store, headers, state.encoder)
    {:ok, IO.iodata_to_binary(iodata), %{state | encoder: new_encoder}}
  end

  @spec apply_settings(t(), %{atom => integer}) :: t()
  def apply_settings(%__MODULE__{} = state, settings) when is_map(settings) do
    case Map.fetch(settings, :header_table_size) do
      {:ok, new_size} when is_integer(new_size) and new_size >= 0 ->
        %{
          state
          | decoder: HPAX.Table.resize(state.decoder, new_size),
            encoder: HPAX.Table.resize(state.encoder, new_size)
        }

      _ ->
        state
    end
  end
end
