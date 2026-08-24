defmodule ReactiveProxy.Proxy.Streaming.H1Grammar do
  @moduledoc """
  Pure HTTP/1.1 grammar predicates shared by the two front doors.

  The reverse ingress (`ReactiveProxy.ReverseProxy.Ingress`) and the H1
  forwarder (`ReactiveProxy.Proxy.Streaming.H1PoolForwarder`) both have to
  decide whether a byte sequence off the wire matches the ABNF in RFC 9110 /
  RFC 9112 — and they have to agree, because one refuses the request head and
  the other refuses its framing. Keeping the primitives in one place is what
  makes "the same grammar at both doors" checkable rather than aspirational.

  Everything here is a pure function over binaries: no sockets, no state.
  """

  @tchar ~c"!#$%&'*+-.^_`|~"
  @ows [?\s, ?\t]

  @doc """
  True when `bin` is a non-empty RFC 9110 §5.6.2 `token`.

  Field names, methods and transfer-coding names are all tokens.
  """
  @spec token?(term) :: boolean
  def token?(<<>>), do: false
  def token?(bin) when is_binary(bin), do: all_tchar?(bin)
  def token?(_), do: false

  defp all_tchar?(<<>>), do: true

  defp all_tchar?(<<c, rest::binary>>)
       when c in ?0..?9 or c in ?a..?z or c in ?A..?Z,
       do: all_tchar?(rest)

  defp all_tchar?(<<c, rest::binary>>) do
    if c in @tchar, do: all_tchar?(rest), else: false
  end

  @doc """
  Strips leading and trailing `OWS` (SP / HTAB) — and nothing else.

  Deliberately narrower than `String.trim/1`, which also strips CR, LF, form
  feed and vertical tab. Those are exactly the bytes that make one hop read a
  field differently than the next, so they must survive the trim and be
  refused, not be silently normalised away.
  """
  @spec trim_ows(binary) :: binary
  def trim_ows(bin) when is_binary(bin), do: bin |> trim_ows_leading() |> trim_ows_trailing()

  defp trim_ows_leading(<<c, rest::binary>>) when c in @ows, do: trim_ows_leading(rest)
  defp trim_ows_leading(bin), do: bin

  defp trim_ows_trailing(bin) do
    size = byte_size(bin)

    if size > 0 and :binary.at(bin, size - 1) in @ows do
      trim_ows_trailing(binary_part(bin, 0, size - 1))
    else
      bin
    end
  end

  @doc """
  Parses a `Transfer-Encoding` field value into its lowercased coding names.

  `Transfer-Encoding = #transfer-coding` (RFC 9112 §6.1) and
  `transfer-coding = token *( OWS ";" OWS transfer-parameter )`. An EMPTY list
  element is a parse error, not ignorable whitespace: `,chunked` is not
  `chunked`. Parameters are accepted but not returned — nothing downstream
  reads them, and a strict parameter parser would refuse real clients for no
  gain (the same call the chunk-extension grammar makes).

  Returns `{:ok, names}` or `:error`.

      transfer_codings("gzip, chunked")  #=> {:ok, ["gzip", "chunked"]}
      transfer_codings(",chunked")       #=> :error
  """
  @spec transfer_codings(term) :: {:ok, [binary]} | :error
  def transfer_codings(value) when is_binary(value) do
    value
    |> String.downcase()
    |> :binary.split(",", [:global])
    |> Enum.reduce_while([], fn element, acc ->
      case coding_name(element) do
        name when is_binary(name) -> {:cont, [name | acc]}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      names -> {:ok, Enum.reverse(names)}
    end
  end

  def transfer_codings(_), do: :error

  defp coding_name(element) do
    name = element |> :binary.split(";") |> hd() |> trim_ows()

    if token?(name), do: name, else: :error
  end

  @invalid_host_chars [?@, ?/, ?\\, ??, ?#, ?,, ?\s, ?\t]

  @doc """
  True when a RAW `Host` field value is one no hop should have to interpret.

  Refuses userinfo (`user@host`), a path or query glued on (`host:80/path`,
  `host?x`), a comma list (`host, evil.example`), embedded whitespace and any
  control character. An empty value is invalid too — `Host` is mandatory in
  HTTP/1.1.

  **Validate the RAW value.** `strip_port/1` splits at the FIRST `:`, so
  `Host: probe:8080/path` reaches everything downstream as a clean `probe`
  with the path already silently discarded — that one was forwarded with a
  200, not refused, and the first version of the F9 fix missed it entirely.

  Bracketed IPv6 literals (`[::1]:8080`) contain none of these bytes and pass.
  """
  @spec valid_host_field?(term) :: boolean
  def valid_host_field?(host) when is_binary(host) and byte_size(host) > 0 do
    not String.contains?(host, Enum.map(@invalid_host_chars, &<<&1>>)) and
      not control_char?(host)
  end

  def valid_host_field?(_), do: false

  defp control_char?(<<>>), do: false
  defp control_char?(<<c, _rest::binary>>) when c < 0x20 or c == 0x7F, do: true
  defp control_char?(<<_c, rest::binary>>), do: control_char?(rest)

  @doc """
  Returns the `HTTP-version` token of a raw request line, or `nil`.

  `nil` means the line has no third whitespace-delimited component at all —
  an HTTP/0.9-shaped `GET /` — which the callers already handle elsewhere.
  The token is returned RAW, because that is the only place the difference
  between `HTTP/1.1` and `HTTP/01.01` still exists: `:erlang.decode_packet`
  hands both back as `{1, 1}`.
  """
  @spec version_token(term) :: binary | nil
  def version_token(raw_request_line) when is_binary(raw_request_line) do
    raw_request_line
    |> String.trim_trailing("\n")
    |> String.trim_trailing("\r")
    |> :binary.split(" ", [:global])
    |> case do
      [_method, _target, version] -> version
      _ -> nil
    end
  end

  def version_token(_), do: nil
end
