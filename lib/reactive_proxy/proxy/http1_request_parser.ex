defmodule ReactiveProxy.Proxy.Http1RequestParser do
  @moduledoc """
  Incremental HTTP/1.1 request parser that preserves the raw bytes of the
  request line + header block so the byte-faithful forwarding path can copy
  them to the upstream verbatim.

  See `specs/021-implement-a-byte/contracts/internal-modules.md` §
  Http1RequestParser.

  Uses `:erlang.decode_packet(:http_bin, ...)` for parsing per research R1.
  Pure functional API: no processes, no side effects.
  """

  defstruct state: :awaiting_request_line,
            buffer: <<>>,
            raw_request_line: nil,
            raw_headers: <<>>,
            method: nil,
            path: nil,
            http_version: nil,
            headers: [],
            request_line_length: 0,
            headers_offset: 0

  @type t :: %__MODULE__{}

  @type parsed_request :: %{
          raw_request_line: binary,
          raw_headers: binary,
          method: atom,
          path: binary,
          http_version: {1, 0} | {1, 1},
          headers: [{binary, binary}],
          host: binary,
          content_length: non_neg_integer | nil,
          transfer_encoding: :chunked | :identity,
          upgrade: binary | nil,
          connection_tokens: [atom]
        }

  @spec new() :: t
  def new, do: %__MODULE__{}

  @spec feed(t, binary) ::
          {:incomplete, t}
          | {:complete, parsed_request, binary}
          | {:error, term}
  def feed(%__MODULE__{} = parser, bytes) when is_binary(bytes) do
    parse(%{parser | buffer: parser.buffer <> bytes})
  end

  defp parse(%__MODULE__{state: :awaiting_request_line, buffer: buffer} = parser) do
    case :erlang.decode_packet(:http_bin, buffer, []) do
      {:ok, {:http_request, method, path, version}, rest} ->
        consumed = byte_size(buffer) - byte_size(rest)
        raw_request_line = binary_part(buffer, 0, consumed)

        parser = %{
          parser
          | state: :awaiting_headers,
            buffer: rest,
            raw_request_line: raw_request_line,
            method: normalize_method(method),
            path: normalize_path(path),
            http_version: version,
            request_line_length: consumed
        }

        parse(parser)

      {:more, _} ->
        {:incomplete, parser}

      {:ok, {:http_error, _}, _} ->
        {:error, :malformed_request_line}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse(%__MODULE__{state: :awaiting_headers, buffer: buffer} = parser) do
    case :erlang.decode_packet(:httph_bin, buffer, []) do
      {:ok, :http_eoh, rest} ->
        consumed = byte_size(buffer) - byte_size(rest)
        raw_headers_chunk = binary_part(buffer, 0, consumed)

        parser = %{
          parser
          | state: :complete,
            buffer: rest,
            raw_headers: parser.raw_headers <> raw_headers_chunk
        }

        {:complete, build_parsed(parser), rest}

      {:ok, {:http_header, _, name, _reserved, value}, rest} ->
        consumed = byte_size(buffer) - byte_size(rest)
        raw_headers_chunk = binary_part(buffer, 0, consumed)

        name_bin = if is_atom(name), do: Atom.to_string(name), else: name

        parser = %{
          parser
          | buffer: rest,
            raw_headers: parser.raw_headers <> raw_headers_chunk,
            headers: parser.headers ++ [{name_bin, value}]
        }

        parse(parser)

      {:more, _} ->
        {:incomplete, parser}

      {:ok, {:http_error, _}, _} ->
        {:error, :malformed_header}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec body_framing(parsed_request) :: {:length, non_neg_integer} | :chunked | :no_body
  def body_framing(%{transfer_encoding: :chunked}), do: :chunked
  def body_framing(%{content_length: n}) when is_integer(n) and n > 0, do: {:length, n}
  def body_framing(_), do: :no_body

  # --- helpers ---

  defp build_parsed(%__MODULE__{} = parser) do
    headers = parser.headers
    host = find_header(headers, "host") || ""
    content_length = parse_content_length(find_header(headers, "content-length"))
    transfer_encoding = parse_transfer_encoding(find_header(headers, "transfer-encoding"))
    upgrade = find_header(headers, "upgrade")
    connection_tokens = parse_connection(find_header(headers, "connection"))

    %{
      raw_request_line: parser.raw_request_line,
      raw_headers: parser.raw_headers,
      method: parser.method,
      path: parser.path,
      http_version: parser.http_version,
      headers: headers,
      host: host,
      content_length: content_length,
      transfer_encoding: transfer_encoding,
      upgrade: upgrade,
      connection_tokens: connection_tokens
    }
  end

  defp find_header(headers, lower_name) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(name) == lower_name, do: value
    end)
  end

  defp parse_content_length(nil), do: nil

  defp parse_content_length(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_transfer_encoding(nil), do: :identity

  defp parse_transfer_encoding(value) do
    if String.downcase(value)
       |> String.split(",")
       |> Enum.map(&String.trim/1)
       |> Enum.member?("chunked") do
      :chunked
    else
      :identity
    end
  end

  defp parse_connection(nil), do: []

  defp parse_connection(value) do
    value
    |> String.split(",")
    |> Enum.map(fn token -> token |> String.trim() |> String.downcase() |> safe_to_atom() end)
    |> Enum.reject(&is_nil/1)
  end

  defp safe_to_atom(""), do: nil
  defp safe_to_atom(s), do: String.to_atom(s)

  defp normalize_method(method) when is_atom(method), do: method
  defp normalize_method(method) when is_binary(method), do: String.to_atom(method)

  defp normalize_path({:abs_path, path}), do: path
  defp normalize_path({:absoluteURI, _scheme, _host, _port, path}), do: path
  defp normalize_path({:scheme, host, port}), do: "#{host}:#{port}"
  defp normalize_path(path) when is_binary(path), do: path

  defp normalize_path(other) do
    try do
      to_string(other)
    rescue
      _ -> ""
    end
  end
end
