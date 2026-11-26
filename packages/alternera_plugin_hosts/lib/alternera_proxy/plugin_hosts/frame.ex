defmodule AlterneraProxy.PluginHosts.Frame do
  @moduledoc """
  The frames between the proxy and a plugin host: a 4-byte big-endian length
  of what follows, a 1-byte type, an 8-byte call id and the payload. The
  hello is JSON; a call and its reply are in the host's codec, JSON or, for
  a `:msgpack` host, MessagePack (`pack/2`, `unpack/2`). A `reload` (proxy
  to host) and the `catalogue` that answers it, or that a host sends of id
  0 after reloading on its own, are JSON. A `define` (proxy to host) carries
  a written document (`PluginHosts.Definition`) in the host's codec, and the
  host answers it with a `reply` of the same id; so does a `check`, which
  asks the host to check a document without defining it, and a
  `vocabulary`, which asks what the editor completes in one, and a
  `describe`, which asks for the tables, columns or procedures of a
  database a written route may use. A `variables` (proxy to host, JSON,
  `{"values": {...}}`, id 0) comes before the hello of a host whose entry
  lists tenant variables, and is not answered: the values its routes on
  disk read. A `source` (proxy to host, the host's codec) is a call to one
  of the host's message sources, answered with a `reply` of its id; a
  `messages` (host to proxy, JSON, id 0, not answered) is what a pushing
  source sends to the sink its open named (`PluginHosts.Host.subscribe/3`).

  The id sits outside the payload so `PluginHosts.Host` can route a
  reply to its caller without decoding it; the caller decodes. The port runs
  in stream mode rather than `{:packet, 4}`, so the length is read here and
  checked against a limit before any of the frame is buffered: a host that
  announces a frame of gigabytes is refused at its header.
  """

  @header 9

  @types %{
    hello: 1,
    call: 2,
    reply: 3,
    cancel: 4,
    ping: 5,
    pong: 6,
    reload: 7,
    catalogue: 8,
    define: 9,
    check: 10,
    vocabulary: 11,
    describe: 12,
    variables: 13,
    source: 14,
    messages: 15
  }
  @names Map.new(@types, fn {name, code} -> {code, name} end)

  @type type ::
          :hello
          | :call
          | :reply
          | :cancel
          | :ping
          | :pong
          | :reload
          | :catalogue
          | :define
          | :check
          | :vocabulary
          | :describe
          | :variables
          | :source
          | :messages

  @doc "The frame as iodata."
  @spec encode(type(), non_neg_integer(), iodata()) :: iodata()
  def encode(type, id, payload) do
    [<<@header + IO.iodata_length(payload)::32, Map.fetch!(@types, type)::8, id::64>>, payload]
  end

  @doc """
  The first whole frame in `buffer`: `{:ok, type, id, payload, rest}`,
  `:more` when the frame is not all there yet, or `{:error, reason}` when
  the bytes cannot be a frame (a length under the header or over
  `max_bytes`, an unknown type).
  """
  @spec parse(binary(), pos_integer()) ::
          {:ok, type(), non_neg_integer(), binary(), binary()} | :more | {:error, term()}
  def parse(<<len::32, _::binary>>, max_bytes) when len < @header or len > max_bytes,
    do: {:error, {:frame_length, len}}

  def parse(<<len::32, rest::binary>>, _max_bytes) when byte_size(rest) >= len do
    size = len - @header
    <<code::8, id::64, payload::binary-size(^size), rest::binary>> = rest

    case Map.fetch(@names, code) do
      {:ok, type} -> {:ok, type, id, payload, rest}
      :error -> {:error, {:frame_type, code}}
    end
  end

  def parse(_buffer, _max_bytes), do: :more

  @doc """
  `term` as a call's or reply's payload. In MessagePack a binary that is not
  UTF-8 travels as bytes, which JSON cannot carry. Raises on a term the
  codec cannot write.
  """
  @spec pack(term(), :json | :msgpack) :: binary()
  def pack(term, :json), do: :erlang.iolist_to_binary(:json.encode(term))
  def pack(term, :msgpack), do: term |> bytes() |> Msgpax.pack!(iodata: false)

  @doc "The term in a payload: `{:ok, term}` or `{:error, reason}`."
  @spec unpack(binary(), :json | :msgpack) :: {:ok, term()} | {:error, term()}
  def unpack(payload, :json), do: JSON.decode(payload)
  def unpack(payload, :msgpack), do: Msgpax.unpack(payload)

  defp bytes(term) when is_binary(term),
    do: if(String.valid?(term), do: term, else: Msgpax.Bin.new(term))

  defp bytes(term) when is_list(term), do: Enum.map(term, &bytes/1)
  defp bytes(term) when is_map(term), do: Map.new(term, fn {k, v} -> {k, bytes(v)} end)
  defp bytes(term), do: term

  @doc "The bytes a frame adds to its payload."
  def header_size, do: @header
end
