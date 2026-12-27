defmodule Alternera.Proxy.Streaming.Bridge.HeaderTranslator do
  @moduledoc """
  Bidirectional H2 ↔ H1 header translation primitives for the streaming bridge.

  Pure functions, no I/O. Used by `H2ToH1Translator` and `H1ToH2Translator`.

  See `specs/024-streaming-bridging/contracts/h2-to-h1-translator.md` §
  "Header translation rules (detail)".
  """

  alias Alternera.HeaderUtils
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.Streaming.H1Grammar

  @type h2_header_pair :: {String.t(), String.t()}
  @type h1_header_pair :: {String.t(), String.t()}
  @type request_line :: {method :: String.t(), path :: String.t(), version :: String.t()}

  # RFC 7230 §6.1 hop-by-hop headers. Additionally, anything listed in the
  # `Connection` header's value list is also hop-by-hop and dropped at the
  # boundary.
  #
  # `own_headers/0` are the proxy's own, read at the door and never forwarded:
  # the translation drops them with these.
  @standard_hop_by_hop ~w(connection keep-alive transfer-encoding te trailer
                          upgrade proxy-connection proxy-authenticate
                          proxy-authorization)

  # Headers scrubbed from H2 requests forwarded H2→H2 (the holder path):
  # proxy-internal credentials plus the RFC 9113 §8.2.2 connection-specific
  # set. `te` is handled separately — it survives when its value is exactly
  # "trailers".
  # `http2-settings` belongs here with `upgrade`: it is the other half of an
  # h2c upgrade offer and is named by `Connection`, so it is connection-specific
  # and must not cross into H2. The H1 wire path drops both in
  # `H1PoolForwarder.strip_hop_lines/1`, but that operates on `headers_block`, which
  # this bridge never reads — it takes `parsed.headers`. Without it here, an
  # h2c request that fell through to bridging still carried HTTP2-Settings to
  # the H2 upstream. `own_headers/0` go the same way.
  @h2_request_scrub ~w(proxy-authorization proxy-connection connection
                       keep-alive transfer-encoding upgrade http2-settings)

  # RFC 7230 §3.2.6 token: the set of characters allowed in an HTTP method.
  # Notably excludes SP, CR, LF and other separators — the chars that would
  # let a `:method` value break out of the request line.
  @method_token ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

  # RFC 9113 §8.2.1: a field name/value MUST NOT contain CR (0x0d), LF (0x0a),
  # or NUL (0x00). HPACK (HPAX.decode/2) carries field values as opaque octets
  # and does NOT reject these, so an H2→H1 intermediary MUST validate them
  # before serializing into the textual HTTP/1.1 request head — otherwise an
  # embedded CR/LF injects extra header lines (or a smuggled request) into the
  # outbound request, poisoning the shared pooled H1 connection.
  @forbidden_octets ["\r", "\n", <<0>>]

  # RFC 9113 §8.3: the only pseudo-header fields defined for a request.
  # Anything else — an unknown `:foo`, or a RESPONSE pseudo-header such as
  # `:status` — makes the request malformed.
  @request_pseudo_headers ~w(:method :scheme :authority :path)

  # RFC 9113 §8.2.2: connection-specific fields have no meaning in HTTP/2 and
  # MUST NOT be sent. On the H2→H1 bridge they would be re-serialized into the
  # outbound head; on the direct H2→H2 path they are re-encoded onto a holder
  # every stream of the tenant shares, and the upstream is entitled to answer
  # a connection error for one tenant's bad request.
  @connection_specific_fields ~w(connection keep-alive proxy-connection transfer-encoding upgrade)

  @doc """
  Validate a decoded H2 request head before it is dispatched — translated to an
  outbound H1 request line on the bridge, or HPACK-re-encoded onto a shared
  upstream holder on the direct H2→H2 path. Both doors run this.

  Returns `:ok`, or `{:error, reason}`. The RFC 9113 §8.3 / §8.2 shape rules:
  `:pseudo_after_regular`, `:unknown_pseudo_header` (an undefined `:foo` or a
  response-only `:status`), `:duplicate_pseudo_header`, `:missing_scheme`
  (required for everything but CONNECT), `:uppercase_field_name`,
  `:connection_specific_field` (`connection`, `keep-alive`,
  `proxy-connection`, `transfer-encoding`, `upgrade`) and `:invalid_te` (`te`
  may only be `trailers`). The injection guards:
  `:missing_pseudo_header` (RFC 7540 §8.1.2.3 requires `:method` and `:path`),
  `:invalid_method` (not an RFC 7230 token — would inject into the request
  line), `:invalid_path` (contains CR/LF/SP/NUL — request-line injection /
  HTTP/1.1 request smuggling), `:invalid_authority` (the `:authority` becomes
  the synthesized `Host` header — a CR/LF/NUL there injects header lines), or
  `:invalid_header_value` (a regular field name or value carries CR/LF/NUL —
  the general header-injection / smuggling vector). Callers should RST the
  inbound H2 stream on error rather than forwarding a forged request to the
  upstream.
  """
  @spec validate_request([h2_header_pair()]) ::
          :ok
          | {:error,
             :missing_pseudo_header
             | :duplicate_pseudo_header
             | :pseudo_after_regular
             | :unknown_pseudo_header
             | :missing_scheme
             | :uppercase_field_name
             | :invalid_field_name
             | :connection_specific_field
             | :invalid_te
             | :invalid_method
             | :invalid_path
             | :invalid_authority
             | :invalid_scheme
             | :invalid_header_value}
  def validate_request(decoded) do
    {pseudo, regular} = split_pseudo(decoded)
    method = pseudo_value(pseudo, ":method")
    path = pseudo_value(pseudo, ":path")
    scheme = pseudo_value(pseudo, ":scheme")
    authority = pseudo_value(pseudo, ":authority")

    # Order is deliberate. The structural checks come first so the first
    # failure names the actual problem; then the INJECTION guards (forbidden
    # octets, an embedded colon), because a field name carrying CR/LF is an
    # injection attempt and should be reported as one rather than as the
    # uppercase letter it also happens to contain; then the remaining §8.2 /
    # §8.3 shape rules.
    with :ok <- validate_pseudo_order(decoded),
         :ok <- validate_known_pseudo(pseudo),
         :ok <- validate_no_duplicate_pseudo(pseudo),
         :ok <- validate_required_pseudo(method, path),
         :ok <- validate_method_token(method),
         :ok <- validate_path(path, method),
         :ok <- validate_authority(authority),
         :ok <- validate_regular_fields(regular),
         :ok <- validate_host_field(regular),
         :ok <- validate_scheme(scheme, method),
         :ok <- validate_field_names(regular) do
      validate_connection_specific(regular)
    end
  end

  @doc """
  Kept for callers and tests that predate the validator growing beyond the
  pseudo-headers; `validate_request/1` is the name that describes what it does.
  """
  @spec validate_request_pseudo([h2_header_pair()]) :: :ok | {:error, atom()}
  def validate_request_pseudo(decoded), do: validate_request(decoded)

  @doc """
  Validate a decoded H2 request TRAILER block.

  RFC 9113 §8.3: pseudo-header fields are defined only for the leading header
  block — a trailer section carrying one makes the request malformed. Trailers
  reach an H1 upstream as chunked trailers and an H2 upstream re-encoded on a
  shared holder, so this is checked before either forwards them.

  A trailer name is held to the same grammar as a header name: a lowercase
  token (`field_name?/1`).
  """
  @spec validate_trailers([h2_header_pair()]) ::
          :ok | {:error, :pseudo_in_trailers | :invalid_field_name | :invalid_header_value}
  def validate_trailers(decoded) do
    cond do
      Enum.any?(decoded, fn {k, _v} -> String.starts_with?(k, ":") end) ->
        {:error, :pseudo_in_trailers}

      not Enum.all?(decoded, fn {k, _v} -> field_name?(k) end) ->
        {:error, :invalid_field_name}

      Enum.any?(decoded, fn {_k, v} -> invalid_field_value?(v) end) ->
        {:error, :invalid_header_value}

      true ->
        :ok
    end
  end

  # RFC 9113 §8.3: "All pseudo-header fields MUST appear in a field block
  # before all regular field lines." `split_pseudo/1` is order-agnostic, so
  # this is the only place the ordering is seen at all.
  defp validate_pseudo_order(decoded) do
    decoded
    |> Enum.drop_while(fn {k, _} -> String.starts_with?(k, ":") end)
    |> Enum.any?(fn {k, _} -> String.starts_with?(k, ":") end)
    |> case do
      true -> {:error, :pseudo_after_regular}
      false -> :ok
    end
  end

  # RFC 9113 §8.3: an endpoint MUST treat a request with an undefined or
  # response-only pseudo-header (`:status`) as malformed.
  defp validate_known_pseudo(pseudo) do
    if Enum.all?(pseudo, fn {k, _} -> k in @request_pseudo_headers end) do
      :ok
    else
      {:error, :unknown_pseudo_header}
    end
  end

  # RFC 9113 §8.3.1: `:scheme` is required for every request except CONNECT,
  # and it is a URI scheme (RFC 3986 §3.1: ALPHA *( ALPHA / DIGIT / "+" / "-"
  # / "." )). It is built into the URL rules match on and the exchange is
  # recorded under, as written.
  defp validate_scheme(_scheme, "CONNECT"), do: :ok
  defp validate_scheme(scheme, _method) when not is_binary(scheme), do: {:error, :missing_scheme}
  defp validate_scheme("", _method), do: {:error, :missing_scheme}

  defp validate_scheme(scheme, _method) do
    if Regex.match?(~r/\A[A-Za-z][A-Za-z0-9+.\-]*\z/, scheme),
      do: :ok,
      else: {:error, :invalid_scheme}
  end

  # RFC 9113 §8.2.1: field names MUST be lowercase. An uppercase name is not
  # merely cosmetic — it is a field two hops may read differently, and on the
  # H2→H1 bridge it changes what the upstream matches on.
  #
  # A field name is also a token (RFC 9110 §5.6.2, which §8.2.1 points at).
  # HPACK carries any octets as a name, and `serialize/1` writes it to an
  # HTTP/1.1 upstream as `name: value`: a name with a space or another
  # delimiter in it is a field line the upstream may read as another field.
  defp validate_field_names(regular) do
    cond do
      not Enum.all?(regular, fn {k, _v} -> H1Grammar.token?(k) end) ->
        {:error, :invalid_field_name}

      not Enum.all?(regular, fn {k, _v} -> HeaderUtils.lower_case?(k) end) ->
        {:error, :uppercase_field_name}

      true ->
        :ok
    end
  end

  @doc """
  True when `name` can be an HTTP/2 field name: a token, in lowercase
  (RFC 9113 §8.2.1). Pseudo-header names are not field names.
  """
  @spec field_name?(term()) :: boolean()
  def field_name?(name), do: H1Grammar.token?(name) and HeaderUtils.lower_case?(name)

  # RFC 9113 §8.2.2: connection-specific fields are forbidden, and `te` may
  # carry only the value "trailers".
  defp validate_connection_specific(regular) do
    Enum.reduce_while(regular, :ok, fn {k, v}, :ok ->
      cond do
        k in @connection_specific_fields ->
          {:halt, {:error, :connection_specific_field}}

        # Transfer-coding names are case-insensitive (RFC 9110 §10.1.4), so
        # "Trailers" is the same value as "trailers" — compare downcased.
        k == "te" and not HeaderUtils.lower?(to_string(v), "trailers") ->
          {:halt, {:error, :invalid_te}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  # RFC 9113 §8.3: each pseudo-header field may appear at most once; a request
  # carrying two `:method`/`:path`/`:scheme`/`:authority` MUST be treated as
  # malformed. `pseudo_value/2` only returns the first match, so without this
  # a duplicate would pass validation and any later code that reads the
  # pseudo-headers differently could see the other value.
  defp validate_no_duplicate_pseudo(pseudo) do
    if duplicate_pseudo?(pseudo), do: {:error, :duplicate_pseudo_header}, else: :ok
  end

  defp validate_required_pseudo(method, path) do
    if is_nil(method) or is_nil(path), do: {:error, :missing_pseudo_header}, else: :ok
  end

  defp validate_method_token(method) do
    if Regex.match?(@method_token, method), do: :ok, else: {:error, :invalid_method}
  end

  defp validate_path(path, method) do
    cond do
      # The request-target is visible ASCII (RFC 9112 §3.2): no space, tab or
      # other control character, which the HTTP/1.1 door refuses as well.
      control_or_space?(path) ->
        {:error, :invalid_path}

      # RFC 9113 §8.3.1 / RFC 7230 §5.3: for non-CONNECT requests `:path` MUST be
      # origin-form (begins with `/`); the asterisk-form `*` is valid only for
      # `OPTIONS`. Without this an absolute-form `:path` (e.g.
      # `http://evil.example.com/x`) would be injected verbatim into the H1
      # request line — a request-line/SSRF vector against forward-proxy-aware
      # upstreams — and a bare `*` on a non-OPTIONS method (`GET *`) would
      # serialize to an invalid request line. (CONNECT is already rejected above:
      # it carries no `:path`, so `is_nil(path)` fires.)
      not (String.starts_with?(path, "/") or (path == "*" and method == "OPTIONS")) ->
        {:error, :invalid_path}

      true ->
        :ok
    end
  end

  defp validate_authority(authority) do
    cond do
      # A present-but-empty `:authority` is malformed. HPACK's static index 1
      # encodes exactly that, and `H2HpackCodecPair` normalizes the decoded
      # `nil` to `""` — so "" here means the peer really sent an empty
      # authority, never that the field was absent (an absent one is `nil`).
      authority == "" ->
        {:error, :invalid_authority}

      is_binary(authority) and forbidden_octet?(authority) ->
        {:error, :invalid_authority}

      # RFC 9113 §8.3.1: `:authority` MUST NOT include a userinfo (`user@host`)
      # component for non-CONNECT requests. `:authority` becomes the synthesized
      # `Host` header, so `attacker@internal.local` would reach the H1 upstream
      # as `Host: attacker@internal.local` — a host-confusion / routing vector.
      is_binary(authority) and :binary.match(authority, HeaderUtils.at_sign()) != :nomatch ->
        {:error, :invalid_authority}

      # The grammar the HTTP/1.1 doors hold a `Host` value to
      # (`H1Grammar.valid_host_field?/1`): no path, query, comma list or
      # whitespace glued on, no byte outside US-ASCII, and a port that is a
      # port. The site lookup and the rules read the part before the first
      # colon, so `site.example:1, evil.example` was admitted and matched as
      # `site.example` while the upstream of a `:preserve` site was sent the
      # whole text, as `:authority` or as the bridge's `Host`.
      is_binary(authority) and not H1Grammar.valid_host_field?(authority) ->
        {:error, :invalid_authority}

      true ->
        :ok
    end
  end

  # A `host` field is held to the same grammar as `:authority`: the reverse
  # door admits a stream without `:authority` by it, and the forward door
  # reads a target from it (`H2HostOverride`).
  defp validate_host_field(regular) do
    if Enum.any?(regular, fn
         {"host", value} -> not H1Grammar.valid_host_field?(value)
         _field -> false
       end),
       do: {:error, :invalid_authority},
       else: :ok
  end

  # Reject CR/LF/NUL in names/values, and a colon embedded in a regular
  # field name. RFC 9113 §8.2.1 forbids colons in non-pseudo field names but
  # HPACK decode doesn't enforce it; `serialize/1` would emit `x-foo:bar: v`,
  # which an H1 parser splits at the first colon into a different field — a
  # header-injection vector.
  defp validate_regular_fields(regular) do
    if Enum.any?(regular, fn {k, v} ->
         forbidden_octet?(k) or :binary.match(k, HeaderUtils.colon()) != :nomatch or
           invalid_field_value?(v)
       end) do
      {:error, :invalid_header_value}
    else
      :ok
    end
  end

  # RFC 9113 §8.2.1: no CR, LF or NUL, and no SP or HTAB at either end; a
  # value that starts or ends with one is malformed. A rule matched `admin `
  # as written while an HTTP/1.1 origin, trimming OWS, read `admin`. The
  # other control characters (all but HTAB, and DEL) are refused because the
  # HTTP/1.1 door refuses them (`Http1Head.invalid_field_line?/1`), so a
  # value means the same at both doors.
  defp invalid_field_value?(value) when is_binary(value) do
    forbidden_octet?(value) or edge_whitespace?(value) or control_char?(value)
  end

  defp invalid_field_value?(_value), do: false

  defp edge_whitespace?(""), do: false

  defp edge_whitespace?(value) do
    :binary.first(value) in [?\s, ?\t] or :binary.last(value) in [?\s, ?\t]
  end

  defp control_char?(<<>>), do: false
  defp control_char?(<<?\t, rest::binary>>), do: control_char?(rest)
  defp control_char?(<<c, _rest::binary>>) when c < 0x20 or c == 0x7F, do: true
  defp control_char?(<<_c, rest::binary>>), do: control_char?(rest)

  defp control_or_space?(<<>>), do: false
  defp control_or_space?(<<c, _rest::binary>>) when c <= 0x20 or c == 0x7F, do: true
  defp control_or_space?(<<_c, rest::binary>>), do: control_or_space?(rest)

  # RFC 9113 §8.3: detect a repeated pseudo-header name (`:method`, `:path`,
  # `:scheme`, `:authority`).
  defp duplicate_pseudo?(pseudo) do
    names = Enum.map(pseudo, fn {k, _} -> k end)
    names != Enum.uniq(names)
  end

  @doc """
  True when `value` contains a CR, LF, or NUL octet — forbidden in H2 field
  values (RFC 9113 §8.2.1) and an H1 header/trailer injection vector. Public so
  the trailer translator can reuse the single source of truth.
  """
  @spec forbidden_octet?(term()) :: boolean()
  def forbidden_octet?(value) when is_binary(value),
    do:
      :binary.match(
        value,
        HeaderUtils.pattern(:forbidden_octets, @forbidden_octets)
      ) != :nomatch

  def forbidden_octet?(_), do: false

  ## ── H2 → H1 ───────────────────────────────────────────────────────────

  @doc """
  Translate decoded H2 request headers into `{request_line, h1_headers}`.

  - Pseudo-headers (`:method`, `:path`, `:scheme`, `:authority`) drive the
    request line + Host header
  - Hop-by-hop headers (standard + Connection value-list) are dropped
  - Non-hop-by-hop headers preserved in arrival order, names lowercased
  - Host header synthesized from `:authority` (overrides any inbound Host)
  """
  @spec h2_to_h1([h2_header_pair()], String.t()) :: {request_line(), [h1_header_pair()]}
  def h2_to_h1(decoded, authority_fallback \\ "") do
    {pseudo, regular} = split_pseudo(decoded)
    method = pseudo_value(pseudo, ":method") || "GET"
    path = pseudo_value(pseudo, ":path") || "/"

    # A valid H2 request MAY omit `:authority` (e.g. gRPC over TLS, host via SNI),
    # but an H1/1.1 upstream MUST have a non-empty `Host` (RFC 7230 §5.4) or it
    # 400s. Fall back to the upstream connection target the bridge is dialing.
    authority = resolve_h2_authority(pseudo_value(pseudo, ":authority"), authority_fallback)

    filtered = filter_h2_to_h1_headers(regular)

    # Only emit a Host when we have one (an `:authority` or the target fallback).
    # An empty `Host:` is invalid (RFC 7230 §5.4) — prefer omitting it so the
    # failure is unambiguous rather than synthesizing a blank header.
    h1_headers = maybe_prepend_host(authority, filtered)

    {{method, path, "HTTP/1.1"}, h1_headers}
  end

  defp resolve_h2_authority(a, _fallback) when is_binary(a) and a != "", do: a
  defp resolve_h2_authority(_a, fallback), do: fallback

  defp maybe_prepend_host(a, filtered) when is_binary(a) and a != "", do: [{"host", a} | filtered]
  defp maybe_prepend_host(_a, filtered), do: filtered

  # Drop hop-by-hop AND existing host (we re-synthesize from :authority).
  # `regular` passed `validate_request_pseudo/1` (the translator, the sole
  # caller, runs it first): every name is lower case, taken as it is.
  defp filter_h2_to_h1_headers(regular) do
    hop_set = compute_hop_set(regular)

    # Strip CR/LF/NUL-bearing names/values here too, so a caller that skips
    # `validate_request_pseudo/1` still can't leak an injection octet into the
    # H1 request. This is a SUBSET of the validator, not a replacement: it does
    # NOT reject a colon-in-field-name (`x-foo:bar`, which `serialize/1` would
    # emit as `x-foo:bar: v` — an H1 parser splits it at the first colon).
    # `validate_request_pseudo/1` covers that case, and the sole caller
    # (`H2ToH1Translator`) validates first, so such a name can't reach the wire.
    # Mirrors the inline guard in `response_h1_to_h2`/`response_h2_to_h1`/`h1_to_h2`.
    regular
    |> Enum.reject(fn {k, v} ->
      k in hop_set or k == "host" or forbidden_octet?(k) or forbidden_octet?(v)
    end)
    |> coalesce_cookies()
  end

  # RFC 7540 §8.1.2.5: H2 allows the Cookie header to be split into
  # multiple HPACK entries for compression. When converting to H1 it MUST
  # be concatenated into a single Cookie header using `0x3B 0x20` (`; `).
  # Without this, an H1 upstream that accepts only one Cookie header (per
  # RFC 6265 §5.4) loses every cookie after the first — which broke OAuth
  # callbacks against a customer's ERP-cloud ingress in feature 024.
  defp coalesce_cookies(headers) do
    case Enum.split_with(headers, fn {k, _} -> k == "cookie" end) do
      {[], _} ->
        headers

      {[_single], _} ->
        headers

      {cookies, others} ->
        merged = Enum.map_join(cookies, "; ", fn {_, v} -> v end)
        # Preserve the position of the first cookie header in the list. The
        # original-list index equals the count of preceding NON-cookie headers
        # (nothing before the first cookie is itself a cookie), so it is also
        # the correct insert index into the cookie-stripped `others` list.
        first_cookie_index =
          Enum.find_index(headers, fn {k, _} -> k == "cookie" end)

        List.insert_at(others, first_cookie_index, {"cookie", merged})
    end
  end

  ## ── H2 → H2 request scrub (holder path) ──────────────────────────────

  @doc """
  Scrub a decoded H2 request header list for direct H2→H2 forwarding
  (the `H2ConnectionHolder` path — no bridge translation runs there).

  Drops `proxy-authorization` / `proxy-connection` and the RFC 9113
  §8.2.2 connection-specific headers (`connection`, `keep-alive`,
  `transfer-encoding`, `upgrade`); `te` is dropped unless its value is
  exactly `"trailers"` (case-insensitively). Name matching is
  case-insensitive (`HeaderUtils.lower?/2`: no name is lower-cased; the
  list the door hands over passed `validate_request/1` and is lower case
  already). Survivors keep their arrival order and original
  casing; pseudo-headers (`:method`, …) are never touched.
  """
  @spec scrub_h2_request_headers([h2_header_pair()]) :: [h2_header_pair()]
  def scrub_h2_request_headers(decoded) do
    own = own_headers()

    Enum.reject(decoded, fn {k, v} ->
      cond do
        match?(<<?:, _rest::binary>>, k) -> false
        HeaderUtils.lower_in?(k, @h2_request_scrub) or HeaderUtils.lower_in?(k, own) -> true
        HeaderUtils.lower?(k, "te") -> not HeaderUtils.lower?(String.trim(v), "trailers")
        true -> false
      end
    end)
  end

  ## ── H1 → H2 ───────────────────────────────────────────────────────────

  @doc """
  Translate `{request_line, h1_headers, scheme}` into a decoded H2 header
  list with pseudo-headers first.

  - `:method` ← request line method
  - `:path` ← request line path
  - `:scheme` ← `scheme` parameter (`:http` or `:https`)
  - `:authority` ← Host header value, or `authority_fallback` when the request
    has no usable Host (e.g. absolute-form HTTP/1.0 without Host) — mirrors
    `h2_to_h1/2`'s fallback so a bridged request never goes out with neither
    `:authority` nor `host` (which strict H2 upstreams refuse)
  - Hop-by-hop headers (standard + Connection value-list) dropped
  - Host header consumed for `:authority`; not duplicated as a regular header
  - Remaining header names lowercased (HPACK requires lowercase)
  """
  @spec h1_to_h2(request_line(), [h1_header_pair()], :http | :https, String.t()) ::
          [h2_header_pair()]
  def h1_to_h2({method, path, _version}, h1_headers, scheme, authority_fallback \\ "") do
    host_value =
      Enum.find_value(h1_headers, "", fn {k, v} ->
        if HeaderUtils.lower?(k, "host"), do: v
      end)

    host_value = if host_value == "", do: authority_fallback, else: host_value

    hop_set = compute_hop_set(h1_headers)

    regular =
      h1_headers
      # `h1_headers` is the door's list: `parsed.headers` and what the door
      # adds to it, every name lower case already, taken as it is.
      |> Enum.reject(fn {k, v} ->
        cond do
          # Drop any field whose name/value carries CR/LF/NUL before it reaches
          # HPACK. RFC 9113 §8.2.1 forbids these octets in H2 field values; a strict
          # upstream (or validating intermediary) answers with a connection-level
          # GOAWAY(PROTOCOL_ERROR), and because the holder is shared across streams
          # (and tenants) a single poisoned request would tear down every in-flight
          # stream. Mirrors `validate_request_pseudo/1`'s request-direction guard.
          forbidden_octet?(k) or forbidden_octet?(v) ->
            true

          # RFC 7540 §8.1.2.2: `te` is hop-by-hop EXCEPT the value `trailers` —
          # the only TE value permitted in an H2 request. Preserve `TE: trailers`
          # so the client's trailer intent survives the bridge (matching the
          # H2→H2 carve-out); drop any other TE value (which H2 forbids).
          k == "te" ->
            not HeaderUtils.lower?(String.trim(v), "trailers")

          # Drop any client-supplied colon-prefixed header (e.g. a literal
          # `:method:` line). Left in, it would be lowercased into a second
          # `:method`/`:path`/… pseudo-header on the H2 side; RFC 7540 §8.1.2.1
          # forbids duplicate pseudo-headers, so a conformant upstream RSTs the
          # stream — which on a shared holder can disrupt other tenants' streams.
          String.starts_with?(k, ":") ->
            true

          # Drop hop-by-hop and the Host header (replaced by :authority above).
          # `Accept-Encoding` is deliberately PRESERVED (forwarded verbatim): the
          # bridge is byte-faithful, so the client's content-coding negotiation
          # must reach the upstream untouched. Response DATA is forwarded verbatim
          # (Content-Encoding intact), and both inspection (InspectionBuffer) and
          # recording (`Recording.needs_recorder_pipeline?` →
          # `BodyStorage.decompress_response_body`) decompress their own copies —
          # so a compressed upstream body is handled correctly without rewriting
          # the request. Mirrors the H2-inbound direction (`h2_to_h1/2`), which
          # never stripped Accept-Encoding.
          true ->
            k in hop_set or k == "host"
        end
      end)

    pseudo =
      [
        {":method", method},
        {":path", path},
        {":scheme", Atom.to_string(scheme)}
      ] ++ authority_pseudo(host_value)

    pseudo ++ regular
  end

  # RFC 7540 §8.1.2.3: `:authority` SHOULD be OMITTED when unknown, not sent as
  # an empty string. A `{":authority", ""}` (no inbound Host header) makes strict
  # H2 upstreams answer GOAWAY(PROTOCOL_ERROR), tearing down the shared holder
  # for every tenant on it.
  # RFC 9113 §8.3.1: `:authority` MUST NOT carry CR/LF/NUL (a header-injection
  # octet) or a userinfo (`user@host`) component. On the H1→H2 direction the
  # inbound `Host` value flows straight here — the `forbidden_octet?` filter on
  # the `regular` pipeline above never sees it, because it was split out for
  # `:authority`. A poisoned value (`Host: internal\r\nX: y`, or a plain
  # `Host: user@host`) would draw a connection-level GOAWAY(PROTOCOL_ERROR) from
  # a strict upstream and, because the `H2ConnectionHolder` is shared across
  # streams (and tenants), tear down every concurrent stream on it. Mirror the
  # H2→H1 `validate_request_pseudo/1` authority guard: drop the authority rather
  # than forward a poisoned one (an omitted `:authority` fails at most this one
  # stream; a poisoned one fails the whole shared connection).
  defp authority_pseudo(host) when is_binary(host) and host != "" do
    if forbidden_octet?(host) or :binary.match(host, HeaderUtils.at_sign()) != :nomatch do
      []
    else
      [{":authority", host}]
    end
  end

  defp authority_pseudo(_), do: []

  ## ── H1 response → H2 response ────────────────────────────────────────

  @doc """
  Translate `(status_code, h1_response_headers)` into a decoded H2 response
  header list with `:status` pseudo-header first and hop-by-hop dropped.
  """
  @spec response_h1_to_h2(non_neg_integer(), [h1_header_pair()]) :: [h2_header_pair()]
  def response_h1_to_h2(status_code, h1_headers) when is_integer(status_code) do
    hop_set = compute_hop_set(h1_headers)

    regular =
      h1_headers
      |> Enum.reject(fn {k, _} -> HeaderUtils.lower_in?(k, hop_set) end)
      # RFC 7540 §8.1.2.4: an informational (1xx) response MUST NOT carry
      # `content-length` (nor transfer-encoding) — a strict H2 client GOAWAYs
      # the whole connection. An H1 upstream can emit `Content-Length: 0` on a
      # 100/103, and since this function is now used to forward interim 1xx
      # (103 Early Hints), strip body-framing on 1xx.
      |> reject_informational_body_framing(status_code)
      # Reject CR/LF/NUL before the values reach HPACK on the downstream H2
      # connection. A misbehaving H1 upstream can emit obs-folded / non-RFC 7230
      # values; RFC 9113 §8.2.1 forbids these octets and a strict H2 client
      # answers with a connection-level PROTOCOL_ERROR. Mirrors response_h2_to_h1.
      # The names are an HTTP/1.1 upstream's parsed head: lower case already
      # (`Http1Head.parse_header_lines_with_case/1`).
      |> Enum.reject(fn {k, v} ->
        forbidden_octet?(k) or forbidden_octet?(v) or not H1Grammar.token?(k)
      end)
      |> canonicalize_content_length()

    [{":status", Integer.to_string(status_code)} | regular]
  end

  # RFC 9113 §8.2.1 / RFC 9110 §8.6: duplicate or malformed `content-length`
  # makes an H2 message malformed — a strict client answers with a stream
  # error, and a lenient one may read a different byte count than the bridge
  # actually relays (H1Connection frames the wire read off the FIRST value
  # only). The H2 response body is self-delimiting (DATA + END_STREAM), so
  # drop the ambiguous header(s) entirely rather than forward them; a single
  # valid value is rewritten to its canonical decimal. Mirrors
  # `H1ToH2Translator.decide_response_framing/4` on the opposite direction.
  # Runs after the downcase step, so names match "content-length" exactly.
  defp canonicalize_content_length(headers) do
    case for {"content-length", v} <- headers, do: v do
      [] ->
        headers

      [single] ->
        case Integer.parse(String.trim(single)) do
          {n, ""} when n >= 0 ->
            Enum.map(headers, fn
              {"content-length", _} -> {"content-length", Integer.to_string(n)}
              pair -> pair
            end)

          _ ->
            strip_content_length(headers)
        end

      _multiple ->
        strip_content_length(headers)
    end
  end

  defp strip_content_length(headers) do
    Enum.reject(headers, fn {k, _} -> k == "content-length" end)
  end

  # RFC 9110 §6.4.1 / §6.1: a server MUST NOT send `content-length` or
  # `transfer-encoding` on a 1xx (Informational) or 204 (No Content) response —
  # zero body bytes follow, so a stray framing header is a desync hazard.
  defp reject_informational_body_framing(headers, status)
       when status in 100..199 or status == 204 do
    Enum.reject(headers, fn {k, _} ->
      HeaderUtils.lower_in?(k, ["content-length", "transfer-encoding"])
    end)
  end

  defp reject_informational_body_framing(headers, _status), do: headers

  ## ── H2 response → H1 response ────────────────────────────────────────

  @doc """
  Translate a decoded H2 response header list back into `{status_code,
  h1_response_headers}`. Hop-by-hop headers dropped; pseudo-headers consumed.
  """
  @spec response_h2_to_h1([h2_header_pair()]) ::
          {non_neg_integer(), [h1_header_pair()]}
  def response_h2_to_h1(decoded) do
    # A well-formed H2 response MUST carry `:status` (RFC 7540 §8.1.2.4); a
    # missing one is a malformed upstream response. Default to `nil` (not
    # `"200"`) so it flows to `parse_status/1`'s 502 fallback rather than being
    # silently forwarded to the client as `HTTP/1.1 200 OK`.
    status =
      decoded
      |> Enum.find_value(nil, fn
        {":status", v} -> v
        _ -> nil
      end)
      |> parse_status()

    regular = Enum.reject(decoded, fn {k, _} -> String.starts_with?(k, ":") end)
    hop_set = compute_hop_set(regular)

    h1 =
      regular
      |> Enum.reject(fn {k, _} -> HeaderUtils.lower_in?(k, hop_set) end)
      # Mirror response_h1_to_h2: strip body-framing headers on 1xx/204 so a
      # non-conformant H2 upstream can't forward a stray content-length /
      # transfer-encoding onto a bodyless H1 response head.
      |> reject_informational_body_framing(status)
      # Drop any upstream response field whose name/value embeds CR/LF/NUL.
      # `serialize/1` emits `[k, ": ", v, "\r\n"]` verbatim, so an unvalidated
      # `\r\n` in a value would inject additional header lines (response
      # splitting) into the H1 head delivered to the inbound client. Mirrors the
      # request-direction `validate_request_pseudo/1` guard.
      # A name that is not a token would be written as a field line the
      # client may read as another field: dropped with the rest.
      |> Enum.reject(fn {k, v} ->
        forbidden_octet?(k) or forbidden_octet?(v) or not H1Grammar.token?(k)
      end)
      |> Enum.map(fn {k, v} -> {HeaderUtils.entering_name(k), v} end)

    {status, h1}
  end

  ## ── Helpers ───────────────────────────────────────────────────────────

  # An upstream H2 server can send a non-numeric/garbage `:status` (`""`,
  # `"200 OK"`, `"invalid"`). `String.to_integer/1` would raise and tear down
  # the translator, so parse defensively and default to 502 when unusable.
  # Suffix leniency is deliberate (`"200 OK"` → 200 — the digits are more
  # faithful than a synthesized 502), but the parsed code must be a valid
  # HTTP status: an out-of-range prefix (`"9999"`) would otherwise be
  # serialized verbatim into the H1 status line.
  defp parse_status(value) when is_binary(value) do
    case Integer.parse(value) do
      {code, _} when code >= 100 and code <= 599 -> code
      _ -> 502
    end
  end

  defp parse_status(_), do: 502

  defp split_pseudo(headers) do
    Enum.split_with(headers, fn {k, _} -> String.starts_with?(k, ":") end)
  end

  defp pseudo_value(pseudo, name) do
    Enum.find_value(pseudo, fn
      {^name, v} -> v
      _ -> nil
    end)
  end

  @doc """
  Serialize an H1 header list into `name: value\\r\\n` iodata (one entry per
  pair, no terminating blank line). Shared by `H1ToH2Translator` and
  `H2ToH1Translator` so the wire format lives in exactly one place. Returns
  iodata; wrap in `IO.iodata_to_binary/1` if a binary is needed.
  """
  @spec serialize([h1_header_pair()]) :: iodata()
  def serialize(headers) do
    Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end)
  end

  @doc """
  Computes the hop-by-hop header set for a request/response: the standard
  list plus any header named in the inbound `Connection` value list
  (RFC 7230 §6.1). Public because `Bridge.TrailerTranslator` calls it.
  """
  @spec compute_hop_set([h1_header_pair() | h2_header_pair()]) :: MapSet.t(String.t())
  def compute_hop_set(headers) do
    connection_values =
      headers
      |> Enum.filter(fn {k, _} -> HeaderUtils.lower?(k, "connection") end)
      |> Enum.flat_map(fn {_, v} ->
        v
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.map(&HeaderUtils.lower_value/1)
      end)

    MapSet.new(own_headers() ++ @standard_hop_by_hop ++ connection_values)
  end

  # A header of these names is the proxy's, whoever wrote it: the call depth,
  # the draft token (`Proxy.DraftCall`), which the door took out already, so
  # one here was set by a step, and on a response what a draft call ran.
  defp own_headers,
    do: [ForwardCall.depth_header(), DraftCall.header(), DraftCall.ran_header()]
end
