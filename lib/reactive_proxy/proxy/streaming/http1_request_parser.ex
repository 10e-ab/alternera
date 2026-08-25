defmodule ReactiveProxy.Proxy.Streaming.Http1RequestParser do
  @moduledoc """
  Incremental HTTP/1.1 request parser that preserves the raw bytes of the
  request line + header block so the byte-faithful forwarding path can copy
  them to the upstream verbatim.

  See `specs/021-implement-a-byte/contracts/internal-modules.md` §
  Http1RequestParser.

  Uses `:erlang.decode_packet(:http_bin, ...)` for parsing per research R1.
  Pure functional API: no processes, no side effects.
  """

  alias ReactiveProxy.Proxy.HeaderUtils
  alias ReactiveProxy.Proxy.Streaming.H1Grammar

  defstruct state: :awaiting_request_line,
            buffer: <<>>,
            raw_request_line: nil,
            raw_headers: <<>>,
            method: nil,
            path: nil,
            request_target_authority: nil,
            request_target_scheme: nil,
            http_version: nil,
            headers: [],
            request_line_length: 0,
            headers_offset: 0

  @type t :: %__MODULE__{}

  @type parsed_request :: %{
          raw_request_line: binary,
          raw_headers: binary,
          # Well-known methods arrive as atoms from `:erlang.decode_packet`
          # (`:GET`, `:POST`, ...); any other method stays a binary — we never
          # mint atoms from wire data.
          method: atom | binary,
          path: binary,
          request_target_authority: {String.t(), :inet.port_number()} | nil,
          # When the request line is in absolute-URI form, the URL's
          # scheme is the authoritative upstream scheme — `Host:` doesn't
          # carry that. `nil` for origin-form requests.
          request_target_scheme: :http | :https | nil,
          http_version: {1, 0} | {1, 1},
          headers: [{binary, binary}],
          host: binary,
          content_length: non_neg_integer | nil,
          transfer_encoding: :chunked | :identity,
          upgrade: binary | nil,
          # Well-known Connection tokens map to atoms (`:close`,
          # `:"keep-alive"`, `:upgrade`, ...); unrecognized tokens are kept
          # as downcased binaries — we never mint atoms from wire data.
          connection_tokens: [atom | binary]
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
            request_target_authority: extract_request_authority(path),
            request_target_scheme: extract_request_target_scheme(path),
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
      request_target_authority: parser.request_target_authority,
      request_target_scheme: parser.request_target_scheme,
      http_version: parser.http_version,
      headers: headers,
      host: host,
      content_length: content_length,
      transfer_encoding: transfer_encoding,
      upgrade: upgrade,
      connection_tokens: connection_tokens
    }
  end

  # Captures the authority component of the request target when the
  # request line is in absolute-URI form (e.g.
  # `GET http://example.com:8080/path HTTP/1.1`). For proxies, this is
  # the *authoritative* upstream target — the `Host:` header may
  # legitimately differ (e.g. Mint's UnsafeProxy emits the proxy's own
  # address as the Host header). Returns nil for origin-form requests.
  defp extract_request_authority({:absoluteURI, scheme, host, port, _path}) do
    host_str = if is_atom(host), do: Atom.to_string(host), else: to_string(host)
    {host_str, normalize_authority_port(scheme, port)}
  end

  defp extract_request_authority(_), do: nil

  defp extract_request_target_scheme({:absoluteURI, scheme, _host, _port, _path})
       when scheme in [:http, :https],
       do: scheme

  defp extract_request_target_scheme({:absoluteURI, scheme, _host, _port, _path})
       when is_binary(scheme) do
    case String.downcase(scheme) do
      "http" -> :http
      "https" -> :https
      _ -> nil
    end
  end

  defp extract_request_target_scheme(_), do: nil

  defp normalize_authority_port(_scheme, port) when is_integer(port) and port > 0, do: port

  defp normalize_authority_port(scheme, port) when is_binary(port) do
    case Integer.parse(port) do
      {n, _} when n > 0 -> n
      _ -> default_port_for(scheme)
    end
  end

  defp normalize_authority_port(scheme, _), do: default_port_for(scheme)

  defp default_port_for(:http), do: 80
  defp default_port_for(:https), do: 443

  defp default_port_for(scheme) when is_binary(scheme) do
    case String.downcase(scheme) do
      "http" -> 80
      "https" -> 443
      _ -> 80
    end
  end

  defp default_port_for(_), do: 80

  defp find_header(headers, lower_name) do
    HeaderUtils.get_header_case_insensitive(headers, lower_name)
  end

  defp parse_content_length(nil), do: nil

  defp parse_content_length(value) do
    # RFC 9112 §6.2: `Content-Length = 1*DIGIT`, surrounded only by OWS.
    # `String.trim/1` would strip Unicode whitespace and `Integer.parse/1`
    # accepts a leading sign, so `5\u00A0` and `+5` both used to read as a
    # clean length here while the raw field went on unchanged — a framing
    # disagreement between us and the next hop. Digits and nothing else.
    case H1Grammar.trim_ows(value) do
      "" -> nil
      trimmed -> if digits_only?(trimmed), do: String.to_integer(trimmed), else: nil
    end
  end

  defp digits_only?(<<>>), do: true
  defp digits_only?(<<c, rest::binary>>) when c in ?0..?9, do: digits_only?(rest)
  defp digits_only?(_), do: false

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
    |> Enum.map(fn token -> token |> String.trim() |> String.downcase() |> connection_token() end)
    |> Enum.reject(&is_nil/1)
  end

  # NEVER use String.to_atom/1 on a client-controlled header value — the
  # Connection header runs through here PRE-AUTH on every inbound H1
  # request, and atoms are never garbage collected, so unique wire tokens
  # would exhaust the atom table and crash the BEAM. Only the well-known
  # tokens consumers actually match on become atoms; anything else stays
  # a downcased binary (consumers do membership checks, so strings are
  # safe and preserve the token for diagnostics).
  defp connection_token(""), do: nil
  defp connection_token("close"), do: :close
  defp connection_token("keep-alive"), do: :"keep-alive"
  defp connection_token("upgrade"), do: :upgrade
  defp connection_token("te"), do: :te
  defp connection_token("trailers"), do: :trailers
  defp connection_token("http2-settings"), do: :"http2-settings"
  defp connection_token("proxy-connection"), do: :"proxy-connection"
  defp connection_token("transfer-encoding"), do: :"transfer-encoding"
  defp connection_token("proxy-authenticate"), do: :"proxy-authenticate"
  defp connection_token("proxy-authorization"), do: :"proxy-authorization"
  defp connection_token(other), do: other

  defp normalize_method(method) when is_atom(method), do: method
  # Unknown methods come off the wire as binaries from `:erlang.decode_packet`
  # — keep them as binaries; minting atoms from client-controlled method
  # names is the same atom-exhaustion vector as the Connection header.
  defp normalize_method(method) when is_binary(method), do: method

  defp normalize_path({:abs_path, path}), do: path
  defp normalize_path({:absoluteURI, _scheme, _host, _port, path}), do: path

  defp normalize_path({:scheme, host, port}) do
    h = if is_atom(host), do: Atom.to_string(host), else: to_string(host)
    p = if is_atom(port), do: Atom.to_string(port), else: to_string(port)
    h <> ":" <> p
  end

  defp normalize_path(path) when is_binary(path), do: path

  defp normalize_path(other) do
    to_string(other)
  rescue
    _ -> ""
  end
end
