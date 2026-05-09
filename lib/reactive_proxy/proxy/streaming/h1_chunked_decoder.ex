defmodule ReactiveProxy.Proxy.Streaming.H1ChunkedDecoder do
  @moduledoc false
  # Streaming chunked-transfer-encoding parser used by `H1Connection.recv_body_to/3`.
  #
  # The decoder does NOT decode chunks into a single body — its job is to
  # find the chunked-encoding terminator so the worker can forward bytes
  # verbatim to the inbound socket and know when to stop. `feed/2`
  # consumes input bytes incrementally; consumed bytes are returned so
  # the caller can forward them; on terminator, `:done` is returned with
  # any bytes past the terminator surfaced as `leftover`.

  defstruct phase: :size_line,
            size_buf: <<>>,
            remaining: 0,
            trailer_buf: <<>>,
            crlf_seen: 0

  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec feed(t(), binary()) ::
          {:done, consumed :: binary(), leftover :: binary()}
          | {:more, consumed :: binary(), t()}
          | {:error, term()}
  def feed(decoder, <<>>), do: {:more, <<>>, decoder}
  def feed(decoder, bytes) when is_binary(bytes), do: do_feed(decoder, bytes, <<>>)

  # ── size line ──────────────────────────────────────────────────────────

  defp do_feed(%__MODULE__{phase: :size_line} = d, bytes, consumed) do
    case :binary.match(bytes, "\r\n") do
      :nomatch ->
        # The whole input is part of the (incomplete) size line.
        {:more, consumed <> bytes, %{d | size_buf: d.size_buf <> bytes}}

      {pos, 2} ->
        line = binary_part(bytes, 0, pos)
        rest = binary_part(bytes, pos + 2, byte_size(bytes) - pos - 2)
        full_line = d.size_buf <> line
        # The size line and its CRLF are part of the verbatim chunked body.
        line_consumed = binary_part(bytes, 0, pos + 2)

        case parse_chunk_size(full_line) do
          {:ok, 0} ->
            new_d = %{d | phase: :trailers, size_buf: <<>>, trailer_buf: <<>>}
            do_feed(new_d, rest, consumed <> line_consumed)

          {:ok, n} ->
            new_d = %{d | phase: :chunk_data, size_buf: <<>>, remaining: n}
            do_feed(new_d, rest, consumed <> line_consumed)

          :error ->
            {:error, :invalid_chunk_size}
        end
    end
  end

  # ── chunk data ─────────────────────────────────────────────────────────

  defp do_feed(%__MODULE__{phase: :chunk_data, remaining: r} = d, bytes, consumed)
       when byte_size(bytes) < r do
    {:more, consumed <> bytes, %{d | remaining: r - byte_size(bytes)}}
  end

  defp do_feed(%__MODULE__{phase: :chunk_data, remaining: r} = d, bytes, consumed) do
    chunk = binary_part(bytes, 0, r)
    rest = binary_part(bytes, r, byte_size(bytes) - r)
    new_d = %{d | phase: :chunk_data_crlf, remaining: 0, crlf_seen: 0}
    do_feed(new_d, rest, consumed <> chunk)
  end

  # ── chunk-data trailing CRLF ───────────────────────────────────────────

  defp do_feed(%__MODULE__{phase: :chunk_data_crlf} = d, <<>>, consumed) do
    {:more, consumed, d}
  end

  defp do_feed(
         %__MODULE__{phase: :chunk_data_crlf, crlf_seen: 0} = d,
         <<"\r\n", rest::binary>>,
         consumed
       ) do
    do_feed(%{d | phase: :size_line}, rest, consumed <> "\r\n")
  end

  defp do_feed(%__MODULE__{phase: :chunk_data_crlf, crlf_seen: 0} = d, <<"\r">>, consumed) do
    {:more, consumed <> "\r", %{d | crlf_seen: 1}}
  end

  defp do_feed(
         %__MODULE__{phase: :chunk_data_crlf, crlf_seen: 1} = d,
         <<"\n", rest::binary>>,
         consumed
       ) do
    do_feed(%{d | phase: :size_line, crlf_seen: 0}, rest, consumed <> "\n")
  end

  defp do_feed(%__MODULE__{phase: :chunk_data_crlf}, _bytes, _consumed) do
    {:error, :missing_chunk_crlf}
  end

  # ── trailers / final terminator ────────────────────────────────────────

  defp do_feed(%__MODULE__{phase: :trailers} = d, bytes, consumed) do
    full = d.trailer_buf <> bytes

    cond do
      # No-trailers case: buffer starts with \r\n (the empty line terminator).
      byte_size(full) >= 2 and binary_part(full, 0, 2) == "\r\n" ->
        bytes_from_input = max(0, 2 - byte_size(d.trailer_buf))
        leftover = binary_part(full, 2, byte_size(full) - 2)

        from_input =
          if bytes_from_input == 0, do: <<>>, else: binary_part(bytes, 0, bytes_from_input)

        {:done, consumed <> from_input, leftover}

      # Need more bytes to decide / find \r\n\r\n.
      :binary.match(full, "\r\n\r\n") == :nomatch ->
        {:more, consumed <> bytes, %{d | trailer_buf: full}}

      true ->
        {pos, 4} = :binary.match(full, "\r\n\r\n")
        section_total = pos + 4
        bytes_from_input = max(0, section_total - byte_size(d.trailer_buf))
        leftover = binary_part(full, section_total, byte_size(full) - section_total)

        from_input =
          if bytes_from_input == 0, do: <<>>, else: binary_part(bytes, 0, bytes_from_input)

        {:done, consumed <> from_input, leftover}
    end
  end

  defp parse_chunk_size(line) do
    [hex_part | _] = String.split(line, ";", parts: 2)

    case Integer.parse(String.trim(hex_part), 16) do
      {n, _} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end
end
