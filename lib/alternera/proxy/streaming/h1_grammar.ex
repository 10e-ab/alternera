defmodule Alternera.Proxy.Streaming.H1Grammar do
  @moduledoc """
  Pure HTTP/1.1 grammar predicates shared by the two front doors.

  The reverse ingress (`Alternera.ReverseProxy.Ingress`) and the H1
  forwarder (`Alternera.Proxy.Streaming.H1PoolForwarder`) both have to
  decide whether a byte sequence off the wire matches the ABNF in RFC 9110 /
  RFC 9112 — and they have to agree, because one refuses the request head and
  the other refuses its framing. Keeping the primitives in one place is what
  makes "the same grammar at both doors" checkable rather than aspirational.

  Everything here is a pure function over binaries: no sockets, no state.
  """

  use Boundary, top_level?: true, deps: [], exports: :all

  # 2^63 - 1, which takes 19 decimal digits. A longer value is refused before
  # it is parsed, so a 64 KiB run of digits never becomes a bignum; that also
  # refuses a value padded past 19 digits with leading zeros.
  @max_framing_length 9_223_372_036_854_775_807
  @max_framing_digits 19

  @tchar ~c"!#$%&'*+-.^_`|~"
  @ows [?\s, ?\t]

  # The `tchar`s names are made of; the rest are in `@tchar`.
  defguardp name_char(c)
            when c in ?a..?z or c == ?- or c in ?A..?Z or c in ?0..?9

  # No C0 control and no DEL: what a field value may hold besides HTAB.
  defguardp text_char(c) when c >= 0x20 and c != 0x7F

  # Visible US-ASCII.
  defguardp visible_char(c) when c in 0x21..0x7E

  @doc """
  True when `bin` is a non-empty RFC 9110 §5.6.2 `token`.

  Field names, methods and transfer-coding names are all tokens.
  """
  @spec token?(term) :: boolean
  def token?(<<>>), do: false

  def token?(bin) when is_binary(bin), do: tchars?(bin)
  def token?(_), do: false

  defp tchars?(<<a, b, c, d, rest::binary>>)
       when name_char(a) and name_char(b) and name_char(c) and name_char(d),
       do: tchars?(rest)

  defp tchars?(<<c, rest::binary>>) when name_char(c) or c in @tchar, do: tchars?(rest)
  defp tchars?(<<>>), do: true
  defp tchars?(_other), do: false

  @doc """
  The size of the field name of a raw field line, when the line is a
  `token` directly followed by a colon; `nil` for any other line (no colon,
  an empty name, a byte that is no `tchar` before the first colon).

  One pass that both finds the colon and holds the name to `token?/1`: a
  colon is no `tchar`, so the name ends at the first one.
  """
  @spec field_name_size(binary) :: pos_integer | nil
  def field_name_size(line) when is_binary(line), do: field_name_size(line, 0)

  defp field_name_size(<<a, b, c, d, rest::binary>>, n)
       when name_char(a) and name_char(b) and name_char(c) and name_char(d),
       do: field_name_size(rest, n + 4)

  defp field_name_size(<<c, rest::binary>>, n) when name_char(c), do: field_name_size(rest, n + 1)
  defp field_name_size(<<?:, _value::binary>>, n) when n > 0, do: n
  defp field_name_size(<<c, rest::binary>>, n) when c in @tchar, do: field_name_size(rest, n + 1)
  defp field_name_size(_other, _n), do: nil

  @doc """
  True when `c` is a single RFC 9110 §5.6.2 `tchar`.

  The byte-level primitive under `token?/1`, exposed because scanners that
  walk a line one byte at a time (chunk extensions, trailer field names)
  need to ask about the *next* byte rather than a whole slice.
  """
  @spec tchar?(byte) :: boolean
  def tchar?(c) when c in ?0..?9 or c in ?a..?z or c in ?A..?Z, do: true
  def tchar?(c) when is_integer(c), do: c in @tchar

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
  reads them. Note this is NOT the call `chunk_ext?/1` makes: a
  transfer-parameter rides in a header field whose line boundaries the
  field-line grammar has already settled, whereas a chunk extension rides on
  the line that decides where the next chunk begins.

  Returns `{:ok, names}` or `:error`.

      transfer_codings("gzip, chunked")  #=> {:ok, ["gzip", "chunked"]}
      transfer_codings(",chunked")       #=> :error
  """
  @spec transfer_codings(term) :: {:ok, [binary]} | :error
  def transfer_codings(value) when is_binary(value) do
    case split_list_elements(String.downcase(value)) do
      :error ->
        :error

      elements ->
        elements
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
  end

  def transfer_codings(_), do: :error

  # Split a `#`-list on top-level commas only. A transfer-parameter value may
  # be a quoted-string (RFC 9112 §7) and qdtext includes `,`, so a plain
  # `:binary.split/3` tears `gzip;x="a,b", chunked` into elements that are not
  # codings and refuses a value the ABNF permits. An unterminated quoted
  # string is a parse error.
  defp split_list_elements(value), do: split_list_elements(value, <<>>, [], false)

  defp split_list_elements(<<>>, _current, _acc, true), do: :error

  defp split_list_elements(<<>>, current, acc, false),
    do: Enum.reverse([current | acc])

  defp split_list_elements(<<?\\, c, rest::binary>>, current, acc, true),
    do: split_list_elements(rest, <<current::binary, ?\\, c>>, acc, true)

  defp split_list_elements(<<?", rest::binary>>, current, acc, in_quotes?),
    do: split_list_elements(rest, <<current::binary, ?">>, acc, not in_quotes?)

  defp split_list_elements(<<?,, rest::binary>>, current, acc, false),
    do: split_list_elements(rest, <<>>, [current | acc], false)

  defp split_list_elements(<<c, rest::binary>>, current, acc, in_quotes?),
    do: split_list_elements(rest, <<current::binary, c>>, acc, in_quotes?)

  @doc """
  Where `chunked` sits in a `Transfer-Encoding` field value.

  `:final` — the list parses and ends in exactly one `chunked` (the only
  shape that frames a body as chunked); `:non_final` — `chunked` is present
  but repeated or not last, which RFC 9112 §6.1 forbids; `:absent` — the list
  parses and names no `chunked`; `:error` — the list is not a valid
  `#transfer-coding`.

  This lives here, not in each door, because request and response sides and
  both front doors must classify the same bytes the same way — a hop that
  reads `,chunked` or `chunked, chunked` differently than we do is what
  request smuggling is made of.
  """
  @spec chunked_coding(term) :: :final | :non_final | :absent | :error
  def chunked_coding(value) do
    case transfer_codings(value) do
      {:ok, codings} ->
        cond do
          List.last(codings) == "chunked" and Enum.count(codings, &(&1 == "chunked")) == 1 ->
            :final

          "chunked" in codings ->
            :non_final

          true ->
            :absent
        end

      :error ->
        :error
    end
  end

  @doc """
  True when `value` is a `Transfer-Encoding` naming `chunked` exactly once,
  last. Shorthand for `chunked_coding/1 == :final`.
  """
  @spec chunked_final?(term) :: boolean
  def chunked_final?(value), do: chunked_coding(value) == :final

  @doc """
  Parses a `Content-Length` field value.

  `Content-Length = 1*DIGIT` (RFC 9112 §6.2), surrounded only by OWS (RFC
  9110 §5.5). Everything else is `:error` — `Integer.parse/1` accepts a
  leading sign and trailing junk (`+5`, `5xyz`, the comma list `5, 10` all
  read as 5), and `String.trim/1` strips Unicode whitespace, so `5\u00A0`
  would frame as 5 here while the raw field went to the next hop verbatim.
  Either way the two hops disagree about where the body ends on a pooled
  keep-alive connection.

      content_length_value("5")      #=> {:ok, 5}
      content_length_value(" 5\t")   #=> {:ok, 5}
      content_length_value("+5")     #=> :error

  A length above 2^63 - 1 is refused too (`within_framing_length/1`). The field goes to the
  next hop as written, and a hop that reads it into a 64-bit integer without
  an overflow check frames 2^64 + 5 as 5.
  """
  @spec content_length_value(term) :: {:ok, non_neg_integer} | :error
  def content_length_value(value) when is_binary(value) do
    case trim_ows(value) do
      "" ->
        :error

      trimmed ->
        if byte_size(trimmed) <= @max_framing_digits and digits_only?(trimmed) do
          within_framing_length(String.to_integer(trimmed))
        else
          :error
        end
    end
  end

  def content_length_value(_), do: :error

  @doc """
  `{:ok, n}` when `n` is a body or chunk length either door accepts, at most
  the largest 64-bit signed integer; `:error` otherwise. Shared by
  `Content-Length` and the chunk-size line.
  """
  @spec within_framing_length(non_neg_integer) :: {:ok, non_neg_integer} | :error
  def within_framing_length(n) when n <= @max_framing_length, do: {:ok, n}
  def within_framing_length(_n), do: :error

  defp digits_only?(<<>>), do: true
  defp digits_only?(<<c, rest::binary>>) when c in ?0..?9, do: digits_only?(rest)
  defp digits_only?(_), do: false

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

  A byte outside US-ASCII is refused too: `uri-host` has none (an
  internationalised name arrives in its `xn--` form), and the dial converts
  the host with `String.to_charlist/1`, which raises on bytes that are not
  valid UTF-8. So is a port that is not a port (`valid_authority_port?/1`):
  the door dials the number it reads while the next hop is sent the text.
  """
  @spec valid_host_field?(term) :: boolean
  def valid_host_field?(host) when is_binary(host) and byte_size(host) > 0 do
    match?({:ok, _host, _port, ""}, plain_authority(host)) or
      (host_bytes?(host) and valid_authority_port?(host))
  end

  def valid_host_field?(_), do: false

  # One pass over the bytes rather than a search for the eight characters
  # and a second scan: `String.contains?/2` given a list builds its search
  # structure on every call, and this runs for every request at every door.
  defp host_bytes?(<<>>), do: true

  defp host_bytes?(<<c, _rest::binary>>)
       when c < 0x20 or c >= 0x7F or c in @invalid_host_chars,
       do: false

  defp host_bytes?(<<_c, rest::binary>>), do: host_bytes?(rest)

  @doc """
  True when the port of an authority (`host`, `host:8080`, `[::1]:8080`) is
  one every hop reads alike: absent, empty (`host:`, RFC 3986 §3.2.3), or
  digits alone naming a port from 1 to 65535.

  The doors took the port with `Integer.parse/1`, which keeps the digits it
  finds and drops the rest: `Host: internal.example:80abc` and `a:80:x` were
  dialed on port 80 while the value was forwarded and recorded as written,
  for a next hop or a rule comparing the text to read another authority.
  An address with colons outside brackets (`::1`) fails here as well; it was
  split at its first colon.
  """
  @spec valid_authority_port?(binary) :: boolean
  def valid_authority_port?("[" <> _ = authority) do
    case :binary.split(authority, "]") do
      [_address, ""] -> true
      [_address, ":" <> port] -> port?(port)
      _ -> false
    end
  end

  def valid_authority_port?(authority) when is_binary(authority), do: port_after_colon?(authority)

  # The text after the first colon, found byte by byte: `:binary.split/2`
  # given `":"` compiles a search pattern on every call.
  defp port_after_colon?(<<>>), do: true
  defp port_after_colon?(<<?:, port::binary>>), do: port?(port)
  defp port_after_colon?(<<_c, rest::binary>>), do: port_after_colon?(rest)

  defp port?(""), do: true

  defp port?(port) when byte_size(port) <= 5 do
    digits_only?(port) and String.to_integer(port) in 1..65_535
  end

  defp port?(_), do: false

  @doc """
  The host and the port of an authority in its everyday form, read in one
  pass: letters, digits, `-`, `.` and `_`, then optionally a colon and a port
  `valid_authority_port?/1` accepts. The authority may be followed by the rest
  of an absolute-form target, from its `/`, `?` or `#`.

  `{:ok, host, port, rest}`, the port `nil` when absent or empty and `rest`
  what follows the authority (`""` when nothing does); `:error` for
  every other form (userinfo, an IPv6 literal, an empty host, a port that is
  none), which says nothing about whether it is valid: the caller asks the
  full check. What it does read, `URI.parse/1` reads the same.
  """
  @spec plain_authority(binary) :: {:ok, binary, 1..65_535 | nil, binary} | :error
  def plain_authority(text) when is_binary(text), do: plain_host(text, text, 0)

  defp plain_host(<<c, rest::binary>>, text, n) when name_char(c) or c == ?. or c == ?_,
    do: plain_host(rest, text, n + 1)

  defp plain_host(_rest, _text, 0), do: :error

  defp plain_host(<<?:, rest::binary>>, text, n),
    do: plain_port(rest, binary_part(text, 0, n), 0, 0)

  defp plain_host(rest, text, n), do: plain_end(rest, binary_part(text, 0, n), nil)

  defp plain_port(<<c, rest::binary>>, host, port, digits) when c in ?0..?9 and digits < 5,
    do: plain_port(rest, host, port * 10 + c - ?0, digits + 1)

  defp plain_port(rest, host, _port, 0), do: plain_end(rest, host, nil)

  defp plain_port(rest, host, port, _digits) when port in 1..65_535,
    do: plain_end(rest, host, port)

  defp plain_port(_rest, _host, _port, _digits), do: :error

  defp plain_end(<<>>, host, port), do: {:ok, host, port, <<>>}

  defp plain_end(<<c, _::binary>> = rest, host, port) when c in [?/, ??, ?#],
    do: {:ok, host, port, rest}

  defp plain_end(_rest, _host, _port), do: :error

  # RFC 1035 §2.3.4: a name is at most 253 octets on the wire form clients
  # write (255 with the length octets).
  @max_connect_host_bytes 253

  @doc """
  True when `host` is something a `CONNECT` authority may name: a DNS name
  (letters, digits, `-`, `.` and `_`, with at least one that is not a dot) or
  an IP literal. An IPv6 literal is given with its brackets already removed.

  The host of a `CONNECT` is dialed, resolved and minted a certificate for,
  and every one of those converts it with `String.to_charlist/1`, which
  raises on bytes that are not valid UTF-8. Anything outside this grammar is
  also a name no resolver answers, so the doors refuse it with `400` instead
  of handing it on. An internationalised name arrives in its `xn--` form and
  passes; a raw non-ASCII one, whitespace, a control character, a wildcard,
  userinfo, a path and a zone id (`fe80::1%eth0`) do not.
  """
  @spec connect_host?(term) :: boolean
  def connect_host?(host)
      when is_binary(host) and byte_size(host) in 1..@max_connect_host_bytes do
    cond do
      dns_name?(host) -> true
      ipv6_chars?(host) -> match?({:ok, _}, :inet.parse_ipv6strict_address(to_charlist(host)))
      true -> false
    end
  end

  def connect_host?(_), do: false

  defp dns_name?(host), do: dns_name?(host, false)

  defp dns_name?(<<>>, label_char?), do: label_char?
  defp dns_name?(<<?., rest::binary>>, label_char?), do: dns_name?(rest, label_char?)

  defp dns_name?(<<c, rest::binary>>, _label_char?)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?- or c == ?_,
       do: dns_name?(rest, true)

  defp dns_name?(_, _label_char?), do: false

  # ASCII only, so the charlist conversion in `connect_host?/1` cannot raise.
  defp ipv6_chars?(<<>>), do: true

  defp ipv6_chars?(<<c, rest::binary>>)
       when c in ?0..?9 or c in ?a..?f or c in ?A..?F or c == ?: or c == ?.,
       do: ipv6_chars?(rest)

  defp ipv6_chars?(_), do: false

  @doc """
  The status and version (`"1.1"`) of an upstream's status line, given
  without its CRLF, or `:error` when it is not one we may relay.

  `"HTTP/1." DIGIT SP 3DIGIT [SP reason]` (RFC 9112 §4), a missing reason
  accepted because servers send it. The line goes to the client as it was
  received, so the reason is held to what a field value is
  (`control_char?/1`): a client that ends a line at a bare LF reads what
  follows one as header lines, which nothing here saw, and
  `Transfer-Encoding: chunked` hidden there splits the framing.
  """
  @spec status_line(binary()) :: {:ok, 100..999, binary()} | :error
  def status_line(<<"HTTP/1.", minor, " ", a, b, c, rest::binary>>)
      when minor in ?0..?9 and a in ?0..?9 and b in ?0..?9 and c in ?0..?9 do
    if (rest == "" or binary_part(rest, 0, 1) == " ") and not control_char?(rest),
      do: {:ok, (a - ?0) * 100 + (b - ?0) * 10 + (c - ?0), <<"1.", minor>>},
      else: :error
  end

  def status_line(_line), do: :error

  @doc """
  Whether `text` holds a C0 control other than HTAB, or DEL: bytes no field
  value and no reason phrase may have. obs-text (`0x80`-`0xFF`) is legal.
  """
  @spec control_char?(binary()) :: boolean()
  def control_char?(<<a, b, c, d, e, f, g, h, rest::binary>>)
      when text_char(a) and text_char(b) and text_char(c) and text_char(d) and text_char(e) and
             text_char(f) and text_char(g) and text_char(h),
      do: control_char?(rest)

  def control_char?(<<c, rest::binary>>) when text_char(c) or c == 0x09, do: control_char?(rest)
  def control_char?(<<>>), do: false
  def control_char?(<<_control, _rest::binary>>), do: true

  @doc """
  Whether every byte of `text` is visible US-ASCII (`0x21`-`0x7E`), which is
  what a request-target is made of (RFC 9112 §3.1). True for an empty text.
  """
  @spec visible_ascii?(binary()) :: boolean()
  def visible_ascii?(<<a, b, c, d, e, f, g, h, rest::binary>>)
      when visible_char(a) and visible_char(b) and visible_char(c) and visible_char(d) and
             visible_char(e) and visible_char(f) and visible_char(g) and visible_char(h),
      do: visible_ascii?(rest)

  def visible_ascii?(<<c, rest::binary>>) when visible_char(c), do: visible_ascii?(rest)
  def visible_ascii?(<<>>), do: true
  def visible_ascii?(<<_other, _rest::binary>>), do: false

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

  @doc """
  Returns the request-target of a raw request line as the client wrote it,
  or `nil` when the line does not have three components.

  RAW for the same reason as `version_token/1`: `:erlang.decode_packet`
  hands an `http(s)://` target back in pieces and every other form in a
  shape of its own, so the parsed view cannot say what form was sent.
  """
  @spec request_target(term) :: binary | nil
  def request_target(raw_request_line) when is_binary(raw_request_line) do
    raw_request_line
    |> String.trim_trailing("\n")
    |> String.trim_trailing("\r")
    |> :binary.split(" ", [:global])
    |> case do
      [_method, target, _version] -> target
      _ -> nil
    end
  end

  def request_target(_), do: nil

  @doc """
  Whether a request-target is in a form the doors serve: origin-form, `*`
  (which is `OPTIONS` only, checked elsewhere), or absolute-form with an
  `http://` or `https://` scheme.

  The forwarder reads the authority of an absolute-form target for those two
  schemes only, spelled the way it recognises them. A target in any other
  form (`ws://host/x`, `HTTP://host/x`, `host:80`, `x`) carries no authority
  it can see: it would be routed, matched and recorded by `Host` and reach
  the upstream verbatim, naming whatever host the client chose. On the
  reverse door that is also what the pinned-site check would miss.
  `CONNECT`'s authority-form is not judged here: both doors refuse the
  method first (the forward door serves the `CONNECT` that opens a
  connection elsewhere, in `Proxy.Connect`, and refuses a later one).
  """
  @spec served_request_target?(term) :: boolean
  def served_request_target?("/" <> _), do: true
  def served_request_target?("*"), do: true
  def served_request_target?("http://" <> _), do: true
  def served_request_target?("https://" <> _), do: true
  def served_request_target?(_), do: false

  @doc """
  Whether the path of a request-target is one two hops may read as
  different paths, at the reverse door (security finding F9). Pipelines
  match the path as written, while an upstream that normalises (most
  servers and frameworks do) resolves it first, so `/x/../admin` would miss
  a pipeline guarding `/admin` and still reach `/admin` upstream. A target
  is ambiguous when it holds:

    * a `#` (a fragment is never part of a request-target, RFC 9112 §3.2);
    * a dot segment, `.` or `..` (RFC 3986 §5.2.4), also spelled `%2E`,
      followed by `;parameters` (`/..;/admin`, which Tomcat and its kin
      resolve), or set off by an encoded slash (`/x%2F..%2Fadmin`, which a
      server that decodes before it resolves reads as `../admin`);
    * a backslash, `%5C` or `%00`, which some servers read as `/` or as the
      end of the path.

  An escaped unreserved character (`%61`, `%7E`) is not ambiguous: the
  reverse door decodes it first (`normalize_target/1`). The query is not
  judged, except for `#`. `*` has no path. An absolute-form target is
  judged by the path after its authority. `%2F` inside a segment and
  doubled slashes pass. The forward door does not run this: it forwards
  what a client sends to the origin the client named.
  """
  @spec ambiguous_path?(term) :: boolean
  def ambiguous_path?(target) when is_binary(target) do
    String.contains?(target, "#") or
      target |> target_path() |> path_ambiguous?()
  end

  def ambiguous_path?(_target), do: false

  @doc """
  `target` with every percent-encoded unreserved character of its path
  (ALPHA, DIGIT, `-`, `.`, `_`, `~`) decoded: RFC 3986 §2.3 and §6.2.2.2
  make `/%7Euser` and `/~user` the same URI, so the reverse door hands the
  pipelines and the upstream the one spelling and both read one path. The
  query, the authority and every other escape are kept as they are; an
  escape that is not one (`%Z1`) is left alone. `%2E` becomes `.`, which
  `ambiguous_path?/1` then judges as a dot segment.
  """
  @spec normalize_target(String.t()) :: String.t()
  def normalize_target(target) when is_binary(target) do
    if String.contains?(target, "%") do
      {prefix, path, query} = split_target(target)
      prefix <> decode_unreserved(path, <<>>) <> query
    else
      target
    end
  end

  defp split_target("http://" <> rest), do: split_absolute("http://", rest)
  defp split_target("https://" <> rest), do: split_absolute("https://", rest)

  defp split_target("/" <> _ = target) do
    case :binary.split(target, "?") do
      [path, query] -> {"", path, "?" <> query}
      [path] -> {"", path, ""}
    end
  end

  defp split_target(target), do: {target, "", ""}

  defp split_absolute(scheme, rest) do
    case :binary.match(rest, "/") do
      {at, _} ->
        {"", path, query} = split_target(binary_part(rest, at, byte_size(rest) - at))
        {scheme <> binary_part(rest, 0, at), path, query}

      :nomatch ->
        {scheme <> rest, "", ""}
    end
  end

  defp decode_unreserved(<<>>, acc), do: acc

  defp decode_unreserved(<<?%, h1, h2, rest::binary>> = all, acc) do
    case hex_byte(h1, h2) do
      byte when byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in ~c"-._~" ->
        decode_unreserved(rest, <<acc::binary, byte>>)

      _other ->
        <<_percent, more::binary>> = all
        decode_unreserved(more, <<acc::binary, ?%>>)
    end
  end

  defp decode_unreserved(<<byte, rest::binary>>, acc),
    do: decode_unreserved(rest, <<acc::binary, byte>>)

  defp hex_byte(h1, h2) do
    with d1 when is_integer(d1) <- hex_digit(h1),
         d2 when is_integer(d2) <- hex_digit(h2),
         do: d1 * 16 + d2
  end

  defp hex_digit(c) when c in ?0..?9, do: c - ?0
  defp hex_digit(c) when c in ?a..?f, do: c - ?a + 10
  defp hex_digit(c) when c in ?A..?F, do: c - ?A + 10
  defp hex_digit(_c), do: nil

  defp target_path(target) do
    {_prefix, path, _query} = split_target(target)
    path
  end

  defp path_ambiguous?(path) do
    String.contains?(path, "\\") or escaped_separator?(path) or
      path |> segments() |> Enum.any?(&dot_segment?/1)
  end

  # Segments as a server that decodes `%2F` before it resolves would see
  # them.
  defp segments(path), do: :binary.split(path, ["/", "%2F", "%2f"], [:global])

  # `.` or `..`, spelled with `%2E` or not, before any `;parameters`.
  defp dot_segment?(segment) do
    segment
    |> :binary.split(";")
    |> hd()
    |> :binary.replace(["%2E", "%2e"], ".", [:global])
    |> then(&(&1 in [".", ".."]))
  end

  # `%5C` (a backslash) or `%00` (the end of the path to a C server).
  defp escaped_separator?(<<>>), do: false

  defp escaped_separator?(<<?%, h1, h2, _rest::binary>> = all) do
    case hex_byte(h1, h2) do
      byte when byte in [0x00, ?\\] ->
        true

      _other ->
        <<_percent, more::binary>> = all
        escaped_separator?(more)
    end
  end

  defp escaped_separator?(<<_byte, rest::binary>>), do: escaped_separator?(rest)

  @doc """
  True when `ext` is a valid RFC 9112 §7.1.1 chunk extension list.

  `ext` is the part of a chunk-size line AFTER the first `;` — the caller has
  already split there and validated `chunk-size = 1*HEXDIG` on the left.

      chunk-ext      = *( BWS ";" BWS chunk-ext-name [ BWS "=" BWS chunk-ext-val ] )
      chunk-ext-name = token
      chunk-ext-val  = token / quoted-string

  So `chunk_ext?/1` validates one name/value pair, then loops on each further
  `;`. `BWS` is grammar-legal here and is accepted — unlike whitespace in the
  chunk-size itself, which is not in the ABNF at all and stays refused (N6).

  **Why this is parsed in full when transfer-parameters are not.** A chunk
  extension sits on the line that decides where the next chunk begins, and we
  forward that line's bytes to the upstream verbatim. Accepting a malformed
  extension and forwarding it hands the disagreement to the backend, which is
  request smuggling; refusing is the only safe option we have, because we do
  not re-emit the line canonically. Splitting on `;` is not enough — a
  quoted-string may contain one — hence the scanner.

  The one extension deployed at scale, `;chunk-signature=<hex>` (AWS SigV4
  streaming uploads), is `token "=" token` and passes.
  """
  @spec chunk_ext?(term) :: boolean
  def chunk_ext?(bin) when is_binary(bin), do: ext_name(skip_bws(bin))
  def chunk_ext?(_), do: false

  # RFC 9110 §6.5.1: message framing, routing, request-modifier, authentication
  # and payload-processing fields MUST NOT be generated in a trailer section.
  # The framing pair is the security-critical case — a hop that merges trailers
  # into the header set re-derives framing from them and desyncs from the hop
  # that did not, which is a request-smuggling / response-splitting primitive.
  #
  # Single source of truth for both the H1 trailer refusal
  # (`H1ChunkedDecoder.scan_trailer_line/1`) and the bridge's strip set
  # (`Bridge.TrailerTranslator`). The two answers differ deliberately: the
  # bridge is REWRITING a trailer section into the other protocol, so it can
  # drop a field; H1 -> H1 replays the raw chunked bytes to the other hop, so
  # there is nothing to drop into — the only faithful answer is to refuse.
  #
  # The `alternera-` names are not the RFC's: they are the proxy's own
  # (`ForwardCall.depth_header/0`, `DraftCall.header/0` and
  # `DraftCall.ran_header/0`), and refusing it here is what keeps them off
  # the raw H1 -> H1 replay, on response bodies too, where it answers 502.
  # Spelled out because this list is read at compile time and `ForwardCall`
  # calls this module; a test holds the names together.
  @forbidden_trailer_fields ~w(content-length transfer-encoding host trailer te
    authorization proxy-authorization content-encoding content-type content-range
    alternera-depth alternera-draft alternera-ran)

  @doc """
  The field names forbidden in a trailer section: those of RFC 9110 §6.5.1 and
  the proxy's own headers.

  Lowercased. See `forbidden_trailer_field?/1` for the membership test.
  """
  @spec forbidden_trailer_fields() :: [binary]
  def forbidden_trailer_fields, do: @forbidden_trailer_fields

  @doc """
  True when a trailer field LINE names a field forbidden in a trailer section.

  Takes the raw line (`name: value`) rather than a parsed pair, so it can sit
  beside `Http1Head.invalid_field_line?/1` in the decoder's scan without the
  caller having to parse first. A line with no colon is not this function's
  business — `invalid_field_line?/1` already refuses it.

  Note this asks about a field inside a TRAILER section. A `Trailer:` field in
  the header section is legitimate and unaffected.
  """
  @spec forbidden_trailer_field?(term) :: boolean
  def forbidden_trailer_field?(line) when is_binary(line) do
    case :binary.split(line, ":") do
      [_no_colon] -> false
      [raw_name, _value] -> String.downcase(trim_ows(raw_name)) in @forbidden_trailer_fields
    end
  end

  def forbidden_trailer_field?(_), do: false

  defp ext_name(bin) do
    case take_token(bin) do
      {<<>>, _rest} -> false
      {_name, rest} -> ext_after_name(skip_bws(rest))
    end
  end

  defp ext_after_name(<<?=, rest::binary>>), do: ext_value(skip_bws(rest))
  defp ext_after_name(rest), do: ext_end(rest)

  defp ext_value(<<?", rest::binary>>) do
    case quoted_string_rest(rest) do
      {:ok, after_quote} -> ext_end(skip_bws(after_quote))
      :error -> false
    end
  end

  defp ext_value(bin) do
    case take_token(bin) do
      {<<>>, _rest} -> false
      {_value, rest} -> ext_end(skip_bws(rest))
    end
  end

  defp ext_end(<<>>), do: true
  defp ext_end(<<?;, rest::binary>>), do: ext_name(skip_bws(rest))
  defp ext_end(_), do: false

  # Walks a quoted-string from just after the opening DQUOTE (RFC 9110 §5.6.4):
  #
  #     quoted-string = DQUOTE *( qdtext / quoted-pair ) DQUOTE
  #     qdtext        = HTAB / SP / %x21 / %x23-5B / %x5D-7E / obs-text
  #     quoted-pair   = "\" ( HTAB / SP / VCHAR / obs-text )
  #
  # CR and LF are in neither production, so a quoted-string can never hide the
  # end of the chunk-size line — which is the whole point of scanning it.
  defp quoted_string_rest(<<?", rest::binary>>), do: {:ok, rest}

  defp quoted_string_rest(<<?\\, c, rest::binary>>)
       when c == ?\t or (c >= 0x20 and c != 0x7F),
       do: quoted_string_rest(rest)

  defp quoted_string_rest(<<c, rest::binary>>)
       when c == ?\t or (c >= 0x20 and c != 0x7F and c != ?" and c != ?\\),
       do: quoted_string_rest(rest)

  defp quoted_string_rest(_), do: :error

  defp take_token(bin), do: take_token(bin, 0)

  defp take_token(bin, n) do
    if n < byte_size(bin) and tchar?(:binary.at(bin, n)) do
      take_token(bin, n + 1)
    else
      {binary_part(bin, 0, n), binary_part(bin, n, byte_size(bin) - n)}
    end
  end

  defp skip_bws(<<c, rest::binary>>) when c in @ows, do: skip_bws(rest)
  defp skip_bws(bin), do: bin
end
