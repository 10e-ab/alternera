defmodule ReactiveProxy.Proxy.SecureIngress.Preamble do
  @moduledoc """
  Pure parser for the `rpsr/1` channel-auth preamble (feature 030,
  `specs/030-relay-channel-auth/contracts/preamble_protocol.md` §2–§3).

  The preamble is the first thing inside TLS on a connection whose handshake
  negotiated ALPN `rpsr/1`: an exact magic line, then `key: value` fields,
  terminated by an empty line — at most #{4096} bytes including the
  terminator. Every byte after the terminator belongs to the relayed client
  stream verbatim, so `parse/1` returns it untouched as `rest` (the relay
  deliberately coalesces the preamble and the first relayed bytes into one
  write — the over-read mechanic, research D2).

  Incremental-friendly: `:incomplete` is distinguishable from every invalid
  case, so the caller can recv more and re-feed the grown buffer. No logging
  here — callers own the refusal handling (D6).
  """

  @cap 4096
  @magic "RPSR/1\r\n"

  @typedoc "Parsed preamble fields. Owed-ness of `auth` is the caller's policy (D5)."
  @type fields :: %{
          auth: {scheme :: String.t(), value :: String.t()} | nil,
          client_ip: String.t() | nil,
          client_port: 1..65_535 | nil
        }

  @type error_reason ::
          :cap_exceeded
          | :bad_magic
          | :bad_line
          | :bad_client_ip
          | :duplicate_key
          | :client_port_without_ip

  @doc "The hard preamble cap, terminator included (contract §2)."
  @spec cap_bytes() :: pos_integer()
  def cap_bytes, do: @cap

  @doc """
  Parse a buffer that starts at the preamble's first byte.

  Returns `{:ok, fields, rest}` when the terminator has arrived (`rest` is
  the over-read prefix of the verbatim client stream, possibly `""`),
  `:incomplete` when more bytes could still complete a valid preamble, or
  `{:error, reason}` for a protocol violation.
  """
  @spec parse(binary()) :: {:ok, fields(), binary()} | :incomplete | {:error, error_reason()}
  def parse(buffer) when is_binary(buffer) do
    magic_size = byte_size(@magic)

    cond do
      byte_size(buffer) >= magic_size ->
        case buffer do
          <<@magic, rest::binary>> ->
            parse_lines(rest, magic_size, %{}, MapSet.new())

          _ ->
            {:error, :bad_magic}
        end

      # A short buffer that is still a prefix of the magic may yet become a
      # preamble; anything already diverging never can — refuse now instead
      # of holding the read until the head deadline expires.
      binary_part(@magic, 0, byte_size(buffer)) == buffer ->
        :incomplete

      true ->
        {:error, :bad_magic}
    end
  end

  defp parse_lines(remaining, offset, fields, seen) do
    case :binary.match(remaining, "\r\n") do
      {0, 2} ->
        # The empty line: end of preamble, everything after is the client's.
        if offset + 2 > @cap do
          {:error, :cap_exceeded}
        else
          <<_crlf::binary-size(2), rest::binary>> = remaining
          finalize(fields, rest)
        end

      {pos, 2} ->
        line_end = offset + pos + 2

        if line_end > @cap do
          {:error, :cap_exceeded}
        else
          <<line::binary-size(^pos), _crlf::binary-size(2), rest::binary>> = remaining

          with {:ok, key, value} <- split_line(line),
               :ok <- refuse_duplicate(key, seen) do
            parse_lines(rest, line_end, store_field(fields, key, value), MapSet.put(seen, key))
          end
        end

      :nomatch ->
        # No complete line yet. If a terminator can no longer land inside the
        # cap, the preamble is already oversized.
        if offset + byte_size(remaining) >= @cap do
          {:error, :cap_exceeded}
        else
          :incomplete
        end
    end
  end

  defp split_line(line) do
    with [key, value] <- :binary.split(line, ": "),
         true <- valid_key?(key),
         true <- valid_value?(value) do
      {:ok, key, value}
    else
      _ -> {:error, :bad_line}
    end
  end

  # key = 1*(lowercase alnum / "-")  (contract §2)
  defp valid_key?(""), do: false

  defp valid_key?(key) do
    for(<<c <- key>>, do: c) |> Enum.all?(&(&1 in ?a..?z or &1 in ?0..?9 or &1 == ?-))
  end

  # value = 1*(printable ASCII)  (contract §2; CR/LF cannot appear — the
  # line split already consumed them)
  defp valid_value?(""), do: false

  defp valid_value?(value) do
    for(<<c <- value>>, do: c) |> Enum.all?(&(&1 in 0x20..0x7E))
  end

  defp refuse_duplicate(key, seen) do
    if MapSet.member?(seen, key), do: {:error, :duplicate_key}, else: :ok
  end

  # Unknown keys are ignored (forward compatibility within rpsr/1) but still
  # participate in duplicate detection.
  defp store_field(fields, key, value) when key in ["auth", "client-ip", "client-port"],
    do: Map.put(fields, key, value)

  defp store_field(fields, _key, _value), do: fields

  defp finalize(fields, rest) do
    with {:ok, auth} <- finalize_auth(Map.get(fields, "auth")),
         {:ok, client_ip} <- finalize_client_ip(Map.get(fields, "client-ip")),
         {:ok, client_port} <- finalize_client_port(Map.get(fields, "client-port"), client_ip) do
      {:ok, %{auth: auth, client_ip: client_ip, client_port: client_port}, rest}
    end
  end

  defp finalize_auth(nil), do: {:ok, nil}

  defp finalize_auth(value) do
    case :binary.split(value, " ") do
      [scheme, credential] when scheme != "" and credential != "" ->
        {:ok, {scheme, credential}}

      _ ->
        {:error, :bad_line}
    end
  end

  defp finalize_client_ip(nil), do: {:ok, nil}

  defp finalize_client_ip(value) do
    case :inet.parse_address(String.to_charlist(value)) do
      {:ok, _addr} -> {:ok, value}
      {:error, _} -> {:error, :bad_client_ip}
    end
  end

  defp finalize_client_port(nil, _client_ip), do: {:ok, nil}

  defp finalize_client_port(_value, nil), do: {:error, :client_port_without_ip}

  # Digits only. `Integer.parse/1` alone would accept "+54321" and "0080",
  # neither of which the contract's grammar permits — and this parser is
  # the cross-repo gate, so quietly admitting them is how two conforming
  # implementations end up disagreeing about what the protocol is.
  defp finalize_client_port(value, _client_ip) do
    with true <- canonical_port_digits?(value),
         {port, ""} when port in 1..65_535 <- Integer.parse(value) do
      {:ok, port}
    else
      _ -> {:error, :bad_client_port}
    end
  end

  defp canonical_port_digits?(""), do: false
  # "0080" is all digits and parses to 80, but the grammar has no leading
  # zeros, so accepting it would let two spellings mean the same port.
  defp canonical_port_digits?(<<?0, _rest::binary-size(1), _::binary>>), do: false

  defp canonical_port_digits?(value) do
    for(<<c <- value>>, do: c) |> Enum.all?(&(&1 in ?0..?9))
  end
end
