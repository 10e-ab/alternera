defmodule Alternera.Proxy.Streaming.Bridge.HeaderTranslatorTest do
  @moduledoc """
  Contract test for `Alternera.Proxy.Streaming.Bridge.HeaderTranslator`
  (feature 024 T019).

  Translator does not exist yet (T022 lands the implementation). Test fails
  to compile until then — intended TDD failure.

  Coverage per `specs/024-streaming-bridging/contracts/h2-to-h1-translator.md`
  § "Header translation rules" + the inverse rules for `h1_to_h2`.
  """

  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.Bridge.HeaderTranslator

  describe "h2_to_h1/1 — pseudo-headers → request line + Host" do
    test "extracts method/path and synthesizes Host from :authority" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "api.example.com:8443"},
        {":path", "/v1/items?id=42"},
        {"accept", "application/json"}
      ]

      {{method, path, _version}, h1_headers} = HeaderTranslator.h2_to_h1(decoded)
      assert method == "GET"
      assert path == "/v1/items?id=42"
      assert {"host", "api.example.com:8443"} in h1_headers
      assert {"accept", "application/json"} in h1_headers
    end

    test "falls back to the connection target as Host when :authority is absent" do
      {_rl, h1} =
        HeaderTranslator.h2_to_h1(
          [{":method", "GET"}, {":path", "/"}],
          "upstream.test:8080"
        )

      assert {"host", "upstream.test:8080"} in h1
    end

    test "omits Host (not empty) when :authority and the fallback are both absent" do
      {_rl, h1} = HeaderTranslator.h2_to_h1([{":method", "GET"}, {":path", "/"}])
      refute Enum.any?(h1, fn {k, _} -> k == "host" end)
    end

    test "drops :scheme pseudo-header from outbound H1 headers" do
      decoded = [
        {":method", "POST"},
        {":scheme", "https"},
        {":authority", "h.test"},
        {":path", "/"}
      ]

      {_request_line, h1_headers} = HeaderTranslator.h2_to_h1(decoded)
      refute Enum.any?(h1_headers, fn {k, _} -> k == ":scheme" end)
    end

    test "drops hop-by-hop headers per RFC 7230 §6.1" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "h.test"},
        {":path", "/"},
        {"connection", "keep-alive, x-custom-hop"},
        {"keep-alive", "timeout=5"},
        {"transfer-encoding", "chunked"},
        {"te", "trailers"},
        {"trailer", "x-foo"},
        {"upgrade", "websocket"},
        {"proxy-connection", "keep-alive"},
        {"x-custom-hop", "should-be-dropped-via-connection-list"},
        {"x-keep", "preserved"}
      ]

      {_request_line, h1_headers} = HeaderTranslator.h2_to_h1(decoded)
      header_names = Enum.map(h1_headers, fn {k, _} -> k end)

      for hop <- [
            "connection",
            "keep-alive",
            "transfer-encoding",
            "te",
            "trailer",
            "upgrade",
            "proxy-connection",
            "x-custom-hop"
          ] do
        refute hop in header_names,
               "expected #{hop} to be dropped, header_names=#{inspect(header_names)}"
      end

      assert {"x-keep", "preserved"} in h1_headers
    end

    test "preserves header order for non-pseudo, non-hop-by-hop headers" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "h.test"},
        {":path", "/"},
        {"a-1", "first"},
        {"a-2", "second"},
        {"a-3", "third"}
      ]

      {_, h1_headers} = HeaderTranslator.h2_to_h1(decoded)
      # host comes first or last per impl choice; we only care about relative order of preserved.
      kept = Enum.filter(h1_headers, fn {k, _} -> k in ["a-1", "a-2", "a-3"] end)
      assert kept == [{"a-1", "first"}, {"a-2", "second"}, {"a-3", "third"}]
    end

    # RFC 7540 §8.1.2.5: an H2 client may split its Cookie header into
    # multiple HPACK entries for compression. On conversion to H1 the
    # proxy MUST concatenate them into a single Cookie header using `0x3B
    # 0x20` (`; `). Without this, a strict H1 server (e.g. a sticky-session
    # ingress controller) parses only the first Cookie line and drops
    # every cookie after it — observed in production as 500s on OAuth
    # callbacks where `session=...` and `XSRF-TOKEN=...` were missing.
    test "concatenates multiple cookie headers with `; ` per RFC 7540 §8.1.2.5" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "h.test"},
        {":path", "/"},
        {"cookie", "app-sticky=abc|def"},
        {"cookie", "XSRF-TOKEN=token-uuid"},
        {"cookie", "session=opaque-jwt-value"}
      ]

      {_, h1_headers} = HeaderTranslator.h2_to_h1(decoded)

      cookies = Enum.filter(h1_headers, fn {k, _} -> k == "cookie" end)
      assert length(cookies) == 1, "Expected exactly one cookie header, got #{inspect(cookies)}"

      assert [{"cookie", value}] = cookies

      assert value ==
               "app-sticky=abc|def; XSRF-TOKEN=token-uuid; session=opaque-jwt-value",
             "Cookies must be `; `-joined in original order; got: #{inspect(value)}"
    end

    test "single cookie header passes through unchanged" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "h.test"},
        {":path", "/"},
        {"cookie", "only=one"}
      ]

      {_, h1_headers} = HeaderTranslator.h2_to_h1(decoded)
      assert {"cookie", "only=one"} in h1_headers
      assert Enum.count(h1_headers, fn {k, _} -> k == "cookie" end) == 1
    end

    test "merged cookie preserves position of first cookie in original order" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "h.test"},
        {":path", "/"},
        {"x-before", "1"},
        {"cookie", "a=1"},
        {"x-between", "2"},
        {"cookie", "b=2"},
        {"x-after", "3"}
      ]

      {_, h1_headers} = HeaderTranslator.h2_to_h1(decoded)

      # Strip the synthesized Host header so we look at the body of the list.
      payload = Enum.reject(h1_headers, fn {k, _} -> k == "host" end)

      assert payload == [
               {"x-before", "1"},
               {"cookie", "a=1; b=2"},
               {"x-between", "2"},
               {"x-after", "3"}
             ]
    end

    test "no cookie headers is a no-op" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "h.test"},
        {":path", "/"},
        {"accept", "*/*"}
      ]

      {_, h1_headers} = HeaderTranslator.h2_to_h1(decoded)
      assert Enum.filter(h1_headers, fn {k, _} -> k == "cookie" end) == []
    end
  end

  describe "h1_to_h2/2 — request line + headers → pseudo-headers + regular" do
    test "builds pseudo-headers from request line + Host" do
      request_line = {"POST", "/login", "HTTP/1.1"}

      h1_headers = [
        {"host", "api.example.com:8443"},
        {"content-type", "application/json"},
        {"x-custom", "abc"}
      ]

      decoded = HeaderTranslator.h1_to_h2(request_line, h1_headers, :https)

      assert {":method", "POST"} in decoded
      assert {":path", "/login"} in decoded
      assert {":scheme", "https"} in decoded
      assert {":authority", "api.example.com:8443"} in decoded
      # Host header is consumed for :authority — must not also appear as regular.
      refute Enum.any?(decoded, fn {k, _} -> k == "host" end)
      assert {"content-type", "application/json"} in decoded
      assert {"x-custom", "abc"} in decoded
    end

    test "drops hop-by-hop headers per RFC 7230 §6.1" do
      request_line = {"GET", "/", "HTTP/1.1"}

      h1_headers = [
        {"host", "h.test"},
        {"connection", "keep-alive, x-hop"},
        {"transfer-encoding", "chunked"},
        # Non-`trailers` TE value: hop-by-hop, dropped (H2 forbids it).
        {"te", "gzip"},
        {"upgrade", "websocket"},
        {"keep-alive", "timeout=5"},
        {"trailer", "x"},
        {"proxy-connection", "keep-alive"},
        {"x-hop", "dropped-via-conn-list"},
        {"x-keep", "preserved"}
      ]

      decoded = HeaderTranslator.h1_to_h2(request_line, h1_headers, :http)

      for hop <- [
            "connection",
            "transfer-encoding",
            "te",
            "upgrade",
            "keep-alive",
            "trailer",
            "proxy-connection",
            "x-hop"
          ] do
        refute Enum.any?(decoded, fn {k, _} -> k == hop end),
               "expected #{hop} to be dropped"
      end

      assert {"x-keep", "preserved"} in decoded
    end

    test "preserves TE: trailers (RFC 7540 §8.1.2.2) but drops other TE values" do
      request_line = {"GET", "/", "HTTP/1.1"}

      kept =
        HeaderTranslator.h1_to_h2(request_line, [{"host", "h.test"}, {"te", "trailers"}], :http)

      assert {"te", "trailers"} in kept

      # Case/whitespace-insensitive on the carve-out's value (the name is
      # the parsed list's, lower case already)…
      kept2 =
        HeaderTranslator.h1_to_h2(request_line, [{"host", "h.test"}, {"te", " Trailers "}], :http)

      assert Enum.any?(kept2, fn {k, _} -> k == "te" end)

      # …but a compound/other TE value is still dropped.
      dropped =
        HeaderTranslator.h1_to_h2(
          request_line,
          [{"host", "h.test"}, {"te", "trailers, gzip"}],
          :http
        )

      refute Enum.any?(dropped, fn {k, _} -> k == "te" end)
    end

    test "omits :authority (not empty string) when no Host header (RFC 7540 §8.1.2.3)" do
      # A `{":authority", ""}` makes strict H2 upstreams GOAWAY, tearing down the
      # shared holder for every tenant — omit it instead.
      decoded = HeaderTranslator.h1_to_h2({"GET", "/", "HTTP/1.1"}, [{"x-a", "1"}], :https)
      refute Enum.any?(decoded, fn {k, _} -> k == ":authority" end)
    end

    test "drops :authority when Host carries a userinfo (user@host) component (RFC 9113 §8.3.1)" do
      # A userinfo component in :authority makes strict H2 upstreams GOAWAY the
      # shared holder — omit the authority rather than forward the poisoned value.
      decoded =
        HeaderTranslator.h1_to_h2({"GET", "/", "HTTP/1.1"}, [{"host", "user@internal"}], :https)

      refute Enum.any?(decoded, fn {k, _} -> k == ":authority" end)
    end

    test "drops :authority when Host carries CR/LF/NUL (header injection into :authority)" do
      # The `regular` octet filter never sees the Host value (split out for
      # :authority), so this is the guard that keeps a poisoned Host off the wire.
      for bad <- ["evil\r\nx-injected: 1", "evil\nx", "evil\0x"] do
        decoded = HeaderTranslator.h1_to_h2({"GET", "/", "HTTP/1.1"}, [{"host", bad}], :https)

        refute Enum.any?(decoded, fn {k, _} -> k == ":authority" end),
               "expected :authority dropped for poisoned Host #{inspect(bad)}"
      end
    end

    test "pseudo-headers appear before regular headers (RFC 7540 §8.1.2.1)" do
      request_line = {"GET", "/", "HTTP/1.1"}
      h1_headers = [{"host", "h.test"}, {"x-a", "1"}]

      decoded = HeaderTranslator.h1_to_h2(request_line, h1_headers, :https)

      {pseudo, regular} = Enum.split_with(decoded, fn {k, _} -> String.starts_with?(k, ":") end)
      # Both groups non-empty AND pseudo precedes regular in the original list:
      assert pseudo != []
      assert regular != []

      first_regular_idx =
        Enum.find_index(decoded, fn {k, _} -> not String.starts_with?(k, ":") end)

      last_pseudo_idx =
        Enum.find_index(Enum.reverse(decoded), fn {k, _} -> String.starts_with?(k, ":") end)

      last_pseudo_idx = length(decoded) - 1 - last_pseudo_idx

      assert last_pseudo_idx < first_regular_idx,
             "pseudo-headers must precede regular headers; got #{inspect(decoded)}"
    end

    test "drops request header values/names containing CR/LF/NUL before HPACK" do
      # RFC 9113 §8.2.1 forbids CR/LF/NUL in H2 field values; a strict upstream
      # answers a poisoned request with a connection-level GOAWAY, and because
      # the holder is shared that would tear down every in-flight stream.
      request_line = {"GET", "/", "HTTP/1.1"}

      h1_headers = [
        {"host", "h.test"},
        {"x-evil", "a\r\nx-injected: 1"},
        {"x-evil2\r\ninjected", "v"},
        {"x-ok", "fine"}
      ]

      decoded = HeaderTranslator.h1_to_h2(request_line, h1_headers, :https)

      refute Enum.any?(decoded, fn {k, _} -> k == "x-evil" end)
      refute Enum.any?(decoded, fn {k, _} -> String.starts_with?(k, "x-evil2") end)
      assert {"x-ok", "fine"} in decoded
    end
  end

  describe "response_h1_to_h2/2 — H1 status + headers → H2 response headers" do
    test "encodes :status pseudo-header from H1 status code" do
      decoded = HeaderTranslator.response_h1_to_h2(200, [{"content-type", "text/plain"}])
      assert {":status", "200"} in decoded
      assert {"content-type", "text/plain"} in decoded
    end

    test "drops hop-by-hop response headers" do
      decoded =
        HeaderTranslator.response_h1_to_h2(200, [
          {"connection", "close"},
          {"transfer-encoding", "chunked"},
          {"content-type", "text/plain"}
        ])

      refute Enum.any?(decoded, fn {k, _} -> k == "connection" end)
      refute Enum.any?(decoded, fn {k, _} -> k == "transfer-encoding" end)
      assert {"content-type", "text/plain"} in decoded
    end

    test "drops upstream H1 response values/names with CR/LF/NUL before HPACK" do
      decoded =
        HeaderTranslator.response_h1_to_h2(200, [
          {"x-evil", "a\r\nx-injected: 1"},
          {"x-evil2\r\ninjected", "v"},
          {"content-type", "text/plain"}
        ])

      refute Enum.any?(decoded, fn {k, _} -> k == "x-evil" end)
      refute Enum.any?(decoded, fn {k, _} -> String.starts_with?(k, "x-evil2") end)
      assert {"content-type", "text/plain"} in decoded
    end

    test "strips body-framing from 1xx informational responses (RFC 7540 §8.1.2.4)" do
      for status <- [100, 103] do
        decoded =
          HeaderTranslator.response_h1_to_h2(status, [
            {"content-length", "0"},
            {"transfer-encoding", "chunked"},
            {"link", "</a.css>; rel=preload"}
          ])

        refute Enum.any?(decoded, fn {k, _} -> k == "content-length" end)
        refute Enum.any?(decoded, fn {k, _} -> k == "transfer-encoding" end)
        assert {":status", Integer.to_string(status)} in decoded
        assert {"link", "</a.css>; rel=preload"} in decoded
      end

      # …but a final response keeps its Content-Length.
      assert {"content-length", "5"} in HeaderTranslator.response_h1_to_h2(200, [
               {"content-length", "5"}
             ])
    end

    test "strips duplicate/conflicting content-length (RFC 9113 §8.2.1)" do
      decoded =
        HeaderTranslator.response_h1_to_h2(200, [
          {"content-length", "5"},
          {"content-length", "10"},
          {"content-type", "text/plain"}
        ])

      refute Enum.any?(decoded, fn {k, _} -> k == "content-length" end)
      assert {"content-type", "text/plain"} in decoded
    end

    test "strips malformed content-length (comma-list, hex, junk)" do
      for bad <- ["5, 10", "0x10", "abc", "-1", ""] do
        decoded = HeaderTranslator.response_h1_to_h2(200, [{"content-length", bad}])
        refute Enum.any?(decoded, fn {k, _} -> k == "content-length" end)
      end
    end

    test "rewrites a single valid content-length to canonical decimal" do
      decoded = HeaderTranslator.response_h1_to_h2(200, [{"content-length", " 0007 "}])
      assert {"content-length", "7"} in decoded
    end
  end

  describe "response_h2_to_h1/1 — H2 response headers → H1 status + headers" do
    test "parses numeric :status" do
      assert {200, [{"content-type", "text/plain"}]} =
               HeaderTranslator.response_h2_to_h1([
                 {":status", "200"},
                 {"content-type", "text/plain"}
               ])
    end

    test "defaults to 502 when :status pseudo-header is absent" do
      # A well-formed H2 response MUST carry :status (RFC 7540 §8.1.2.4); a
      # missing one is a malformed upstream response and must not be forwarded
      # to the client as a fabricated 200 OK.
      assert {502, _} = HeaderTranslator.response_h2_to_h1([{"x-foo", "bar"}])
    end

    test "defaults to 502 on a fully non-numeric :status rather than crashing" do
      # A misbehaving upstream can send a non-numeric status; String.to_integer/1
      # would raise and tear down the translator. Fully unparseable → 502.
      for bad <- ["", "invalid", "xx2"] do
        assert {502, _} = HeaderTranslator.response_h2_to_h1([{":status", bad}])
      end
    end

    test "leniently takes the leading integer of a noisy :status without crashing" do
      assert {200, _} = HeaderTranslator.response_h2_to_h1([{":status", "200 OK"}])
    end

    test "drops upstream response header values containing CR/LF/NUL (response splitting)" do
      # serialize/1 emits `[k, ": ", v, "\r\n"]` verbatim, so an unvalidated
      # CR/LF in an upstream value would inject extra header lines into the H1
      # response head delivered to the inbound client.
      {status, h1} =
        HeaderTranslator.response_h2_to_h1([
          {":status", "200"},
          {"x-evil", "bar\r\nSet-Cookie: pwned=1"},
          {"x-ok", "fine"}
        ])

      assert status == 200
      refute Enum.any?(h1, fn {k, _} -> k == "x-evil" end)
      assert {"x-ok", "fine"} in h1
    end

    test "drops response header NAMES containing CR/LF/NUL" do
      {200, h1} =
        HeaderTranslator.response_h2_to_h1([
          {":status", "200"},
          {"x-evil\r\ninjected", "1"},
          {"x-ok", "fine"}
        ])

      assert h1 == [{"x-ok", "fine"}]
    end
  end

  describe "validate_request_pseudo/1 — H2→H1 request-head injection guard" do
    @valid [
      {":method", "GET"},
      {":scheme", "https"},
      {":authority", "api.example.com:8443"},
      {":path", "/v1/items"},
      {"accept", "application/json"}
    ]

    test "accepts a well-formed request" do
      assert HeaderTranslator.validate_request_pseudo(@valid) == :ok
    end

    test "rejects a missing :method or :path" do
      assert HeaderTranslator.validate_request_pseudo([{":path", "/"}]) ==
               {:error, :missing_pseudo_header}

      assert HeaderTranslator.validate_request_pseudo([{":method", "GET"}]) ==
               {:error, :missing_pseudo_header}
    end

    test "rejects a non-token :method (request-line injection)" do
      decoded = [{":method", "GET /admin HTTP/1.1\r\nX: y"}, {":path", "/"}]
      assert HeaderTranslator.validate_request_pseudo(decoded) == {:error, :invalid_method}
    end

    test "rejects CR/LF/SP/NUL in :path" do
      for bad <- ["/a\r\nX: y", "/a b", "/a" <> <<0>>] do
        decoded = [{":method", "GET"}, {":path", bad}]
        assert HeaderTranslator.validate_request_pseudo(decoded) == {:error, :invalid_path}
      end
    end

    # F9 is judged at the reverse door's arrival (`H2HolderCodec`), on what
    # the client sent; the validator, which also checks the path a pipeline
    # wrote at upstream open, leaves a well-formed path alone.
    test "leaves a well-formed :path alone, dot segments included" do
      for path <- ["/x/../admin", "/%61dmin", "/a%2Fb", "/a?x=../y"] do
        decoded = [
          {":method", "GET"},
          {":scheme", "https"},
          {":path", path},
          {":authority", "h.test"}
        ]

        assert HeaderTranslator.validate_request_pseudo(decoded) == :ok, path
      end
    end

    test "rejects absolute-form / non-origin :path (RFC 9113 §8.3.1, SSRF guard)" do
      # An absolute-URI :path would be injected into the H1 request line as
      # `GET http://evil/... HTTP/1.1` — a request-line/SSRF vector against
      # forward-proxy-aware upstreams. Only origin-form (`/…`) or `*` are valid.
      for bad <- ["http://evil.example.com/steal", "https://evil/x", "evil", ""] do
        decoded = [{":method", "GET"}, {":path", bad}, {":authority", "h.test"}]
        assert HeaderTranslator.validate_request_pseudo(decoded) == {:error, :invalid_path}
      end
    end

    test "accepts asterisk-form :path (OPTIONS *)" do
      # `:scheme` is required for every non-CONNECT request (RFC 9113 §8.3.1),
      # so a fixture without one is malformed for a different reason (F22).
      decoded = [
        {":method", "OPTIONS"},
        {":scheme", "https"},
        {":path", "*"},
        {":authority", "h.test"}
      ]

      assert HeaderTranslator.validate_request_pseudo(decoded) == :ok
    end

    test "rejects userinfo in :authority (RFC 9113 §8.3.1, host-confusion guard)" do
      # `:authority` becomes the synthesized Host header; userinfo must not leak.
      for bad <- ["attacker@internal.local", "user:pass@h.test:80", "h.test@evil"] do
        decoded = [{":method", "GET"}, {":path", "/"}, {":authority", bad}]
        assert HeaderTranslator.validate_request_pseudo(decoded) == {:error, :invalid_authority}
      end
    end

    test "rejects a present-but-empty :authority" do
      # HPACK static index 1 is an empty `:authority`, and the codec pair
      # normalizes the decoded `nil` to `""` — so an empty string here means
      # the peer really sent one, not that the field was absent.
      decoded = [{":method", "GET"}, {":path", "/"}, {":authority", ""}]
      assert HeaderTranslator.validate_request_pseudo(decoded) == {:error, :invalid_authority}
    end

    test "rejects CR/LF/NUL in :authority (Host header injection)" do
      # :authority becomes the synthesized Host header. A CR/LF here would
      # inject extra header lines into the outbound H1 request head.
      for bad <- ["evil.test\r\nX-Injected: 1", "evil.test\nX: y", "evil" <> <<0>> <> ".test"] do
        decoded = [{":method", "GET"}, {":path", "/"}, {":authority", bad}]

        assert HeaderTranslator.validate_request_pseudo(decoded) ==
                 {:error, :invalid_authority}
      end
    end

    # The site lookup reads the part before the first colon, so these were
    # admitted as `h.test` while a `:preserve` upstream was sent the whole
    # text. The HTTP/1.1 doors hold `Host` to the same grammar.
    test "rejects an :authority the HTTP/1.1 doors would refuse as Host" do
      for bad <- [
            "h.test:1, evil.example",
            "h.test:80/x?y",
            "h.test: other",
            "h.test:x",
            "h.test:80abc",
            "h.test:99999",
            "h.test\tx",
            "h.tést"
          ] do
        decoded = [{":method", "GET"}, {":scheme", "https"}, {":path", "/"}, {":authority", bad}]

        assert HeaderTranslator.validate_request(decoded) == {:error, :invalid_authority},
               "#{inspect(bad)} was accepted"
      end

      for good <- ["h.test", "h.test:8443", "h.test:", "[::1]:8443", "127.0.0.1:80"] do
        decoded = [
          {":method", "GET"},
          {":scheme", "https"},
          {":path", "/"},
          {":authority", good}
        ]

        assert HeaderTranslator.validate_request(decoded) == :ok, "#{inspect(good)} was refused"
      end
    end

    test "holds a host field to the same grammar" do
      base = [{":method", "GET"}, {":scheme", "https"}, {":path", "/"}]

      for bad <- ["h.test:1, evil.example", "h.test/x", "h.test:x"] do
        assert HeaderTranslator.validate_request(base ++ [{"host", bad}]) ==
                 {:error, :invalid_authority},
               "#{inspect(bad)} was accepted"
      end

      assert HeaderTranslator.validate_request(base ++ [{"host", "h.test:8443"}]) == :ok
    end

    test "rejects CR/LF/NUL in a regular header value (smuggling vector)" do
      # HPACK carries values as opaque octets; a CR/LF lets the value smuggle
      # a second request onto the shared pooled H1 connection.
      decoded = [
        {":method", "POST"},
        {":path", "/"},
        {":authority", "h.test"},
        {"x-trace", "abc\r\nContent-Length: 0\r\n\r\nGET /admin HTTP/1.1"}
      ]

      assert HeaderTranslator.validate_request_pseudo(decoded) ==
               {:error, :invalid_header_value}
    end

    test "rejects CR/LF/NUL in a regular header NAME" do
      decoded = [
        {":method", "GET"},
        {":path", "/"},
        {":authority", "h.test"},
        {"x-evil\r\nInjected", "1"}
      ]

      assert HeaderTranslator.validate_request_pseudo(decoded) ==
               {:error, :invalid_header_value}
    end
  end

  # ── F22 — the nine h2spec cases the validator did not see ──────────────
  #
  # Every one of these was served with a normal 200 where RFC 9113 requires
  # RST_STREAM(PROTOCOL_ERROR). `validate_request/1` is the grown validator;
  # `validate_request_pseudo/1` delegates to it, so the bridge picks all of
  # this up, and `H2HolderCodec.do_open_holder_stream/8` now calls it too so
  # the direct H2→H2 path enforces the same rules.
  describe "validate_request/1 — RFC 9113 §8.2 / §8.3 request shape (F22)" do
    defp valid_request(extra \\ []) do
      [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "api.example.com"},
        {":path", "/v1/items"}
      ] ++ extra
    end

    test "accepts a well-formed request" do
      assert HeaderTranslator.validate_request(valid_request()) == :ok
    end

    # RFC 9113 §8.2.1: a value MUST NOT start or end with SP or HTAB. A rule
    # matching `x-role` equals `admin` did not fire on `admin ` while the
    # HTTP/1.1 origin, trimming OWS, read `admin`. Control characters other
    # than HTAB are refused as the HTTP/1.1 door refuses them.
    test "rejects a field value with surrounding whitespace or a control character" do
      for value <- [" admin", "admin ", "\tadmin", "admin\t", "ad\x01min", "ad\x7Fmin"] do
        assert HeaderTranslator.validate_request(valid_request([{"x-role", value}])) ==
                 {:error, :invalid_header_value},
               "expected #{inspect(value)} to be refused"
      end

      assert HeaderTranslator.validate_request(valid_request([{"x-role", "ad\tmin"}])) == :ok
      assert HeaderTranslator.validate_request(valid_request([{"x-empty", ""}])) == :ok
    end

    test "rejects a :path with a control character or a tab" do
      for path <- ["/a\tb", "/a\x01b", "/a\x7Fb"] do
        decoded =
          Enum.map(valid_request(), fn
            {":path", _} -> {":path", path}
            field -> field
          end)

        assert HeaderTranslator.validate_request(decoded) == {:error, :invalid_path},
               "expected #{inspect(path)} to be refused"
      end
    end

    # RFC 3986 §3.1: scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ). It
    # is built into the recorded and the rule-matched URL as written.
    test "rejects a :scheme that is not a URI scheme" do
      for scheme <- ["ht tp", "https://x", "1http", "ht\rtp"] do
        decoded =
          Enum.map(valid_request(), fn
            {":scheme", _} -> {":scheme", scheme}
            field -> field
          end)

        assert HeaderTranslator.validate_request(decoded) == {:error, :invalid_scheme},
               "expected #{inspect(scheme)} to be refused"
      end
    end

    test "rejects a pseudo-header after a regular field (h2spec 8.1.2.1/4)" do
      decoded = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "api.example.com"},
        {"accept", "*/*"},
        {":path", "/late"}
      ]

      assert HeaderTranslator.validate_request(decoded) == {:error, :pseudo_after_regular}
    end

    test "rejects an unknown pseudo-header (h2spec 8.1.2.1/1)" do
      # Ordering is checked first, so the unknown pseudo goes among the
      # pseudo-headers — otherwise this would report :pseudo_after_regular.
      decoded = [{":foo", "bar"} | valid_request()]

      assert HeaderTranslator.validate_request(decoded) == {:error, :unknown_pseudo_header}
    end

    test "rejects a response pseudo-header in a request (h2spec 8.1.2.1/2)" do
      decoded = [{":status", "200"} | valid_request()]

      assert HeaderTranslator.validate_request(decoded) == {:error, :unknown_pseudo_header}
    end

    test "rejects a missing :scheme (h2spec 8.1.2.3/3)" do
      decoded = [
        {":method", "GET"},
        {":authority", "api.example.com"},
        {":path", "/v1/items"}
      ]

      assert HeaderTranslator.validate_request(decoded) == {:error, :missing_scheme}
    end

    test "allows a missing :scheme for CONNECT (RFC 9113 §8.3.1)" do
      decoded = [{":method", "CONNECT"}, {":authority", "h.test:443"}, {":path", "/"}]

      assert HeaderTranslator.validate_request(decoded) == :ok
    end

    test "rejects an uppercase field name (h2spec 8.1.2/1)" do
      assert HeaderTranslator.validate_request(valid_request([{"X-Test", "1"}])) ==
               {:error, :uppercase_field_name}
    end

    test "rejects connection-specific fields (h2spec 8.1.2.2/1)" do
      for name <- ~w(connection keep-alive proxy-connection transfer-encoding upgrade) do
        assert HeaderTranslator.validate_request(valid_request([{name, "keep-alive"}])) ==
                 {:error, :connection_specific_field},
               "#{name} must be refused"
      end
    end

    test "rejects te with a value other than trailers (h2spec 8.1.2.2/2)" do
      assert HeaderTranslator.validate_request(valid_request([{"te", "trailers, deflate"}])) ==
               {:error, :invalid_te}

      assert HeaderTranslator.validate_request(valid_request([{"te", "trailers"}])) == :ok
    end

    test "te is matched case-insensitively (RFC 9110 §10.1.4)" do
      # Transfer-coding names are case-insensitive, and the scrub this
      # validator replaced downcased before comparing — a byte-exact match
      # turned `te: Trailers` into a reset stream.
      assert HeaderTranslator.validate_request(valid_request([{"te", "Trailers"}])) == :ok
      assert HeaderTranslator.validate_request(valid_request([{"te", "TRAILERS"}])) == :ok
    end

    test "rejects a field name that is not a token (RFC 9113 §8.2.1)" do
      # HPACK carries any octets as a name. Written to an HTTP/1.1 upstream
      # as `name: value`, a name with a space in it is a field line the
      # upstream may read as another field.
      for name <- [
            "transfer-encoding ",
            "x test",
            "x\ttest",
            "x(test)",
            "x\"y",
            "x@y",
            "caf\u00E9"
          ] do
        assert HeaderTranslator.validate_request(valid_request([{name, "1"}])) ==
                 {:error, :invalid_field_name},
               "#{inspect(name)} must be refused"
      end

      # Every tchar is still a name.
      assert HeaderTranslator.validate_request(valid_request([{"x-a_b.c~d!#$%&'*+^`|1", "1"}])) ==
               :ok
    end

    test "an injecting field NAME is reported as an injection, not as an uppercase letter" do
      # Both rules match `x-evil\r\nInjected`; the security-relevant one wins.
      decoded = valid_request([{"x-evil\r\nInjected", "1"}])

      assert HeaderTranslator.validate_request(decoded) == {:error, :invalid_header_value}
    end
  end

  describe "field names in trailers and responses" do
    test "a trailer name that is not a lowercase token is refused" do
      for name <- ["x checksum", "x-checksum ", "X-Checksum"] do
        assert HeaderTranslator.validate_trailers([{name, "abc"}]) ==
                 {:error, :invalid_field_name},
               "#{inspect(name)} must be refused"
      end

      assert HeaderTranslator.validate_trailers([{"x-checksum", "abc"}]) == :ok
    end

    test "an upstream response field whose name is not a token is not relayed" do
      {200, h1} =
        HeaderTranslator.response_h2_to_h1([
          {":status", "200"},
          {"x-ok", "1"},
          {"x bad", "2"},
          {"content-length ", "3"}
        ])

      assert h1 == [{"x-ok", "1"}]

      h2 = HeaderTranslator.response_h1_to_h2(200, [{"x-ok", "1"}, {"x bad", "2"}])
      assert h2 == [{":status", "200"}, {"x-ok", "1"}]
    end
  end

  describe "validate_trailers/1 (F22)" do
    test "rejects a pseudo-header in trailers (h2spec 8.1.2.1/3)" do
      assert HeaderTranslator.validate_trailers([{":method", "GET"}, {"x-checksum", "abc"}]) ==
               {:error, :pseudo_in_trailers}
    end

    test "accepts a regular trailer section" do
      assert HeaderTranslator.validate_trailers([{"x-checksum", "abc"}]) == :ok
    end

    # Values were not checked: on a shared upstream HTTP/2 connection a CR or
    # LF draws a connection error for every tenant's streams on it.
    test "rejects a trailer value the header block would refuse" do
      for value <- ["a\r\nb", "a\x00", " a", "a "] do
        assert HeaderTranslator.validate_trailers([{"x-checksum", value}]) ==
                 {:error, :invalid_header_value},
               "expected #{inspect(value)} to be refused"
      end
    end
  end
end
