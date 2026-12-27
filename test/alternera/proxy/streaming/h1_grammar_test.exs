defmodule Alternera.Proxy.Streaming.H1GrammarTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.H1Grammar

  describe "token?/1" do
    test "accepts every tchar and nothing else" do
      assert H1Grammar.token?("Content-Length")
      assert H1Grammar.token?("X-A!#$%&'*+-.^_`|~9")
      assert H1Grammar.token?("chunked")

      refute H1Grammar.token?("")
      refute H1Grammar.token?("Content Length")
      refute H1Grammar.token?("Content:Length")
      refute H1Grammar.token?("chunked\v")
      refute H1Grammar.token?("chunked\0")
      refute H1Grammar.token?("caf\xC3\xA9")
      refute H1Grammar.token?(nil)
    end
  end

  describe "trim_ows/1" do
    test "strips SP and HTAB only" do
      assert H1Grammar.trim_ows(" \tchunked\t ") == "chunked"
      assert H1Grammar.trim_ows("chunked") == "chunked"
      assert H1Grammar.trim_ows("") == ""
      assert H1Grammar.trim_ows("   ") == ""
    end

    test "keeps the bytes String.trim/1 would silently eat" do
      # This is the whole point of not reaching for `String.trim/1`: CR, form
      # feed and vertical tab are exactly the bytes that make one hop read a
      # field differently than the next, so they must survive to be REFUSED
      # rather than be normalised away into a value we then forward verbatim.
      for byte <- ["\r", "\n", "\f", "\v"] do
        assert H1Grammar.trim_ows("chunked" <> byte) == "chunked" <> byte
        assert String.trim("chunked" <> byte) == "chunked"
      end
    end
  end

  describe "transfer_codings/1" do
    test "parses a well-formed coding list, lowercased" do
      assert H1Grammar.transfer_codings("chunked") == {:ok, ["chunked"]}
      assert H1Grammar.transfer_codings("Chunked") == {:ok, ["chunked"]}
      assert H1Grammar.transfer_codings("gzip, chunked") == {:ok, ["gzip", "chunked"]}
      assert H1Grammar.transfer_codings("gzip\t,\tchunked") == {:ok, ["gzip", "chunked"]}
      assert H1Grammar.transfer_codings("identity") == {:ok, ["identity"]}
    end

    test "keeps the coding name and drops its parameters" do
      # `transfer-coding = token *( OWS ";" OWS transfer-parameter )`. Nothing
      # downstream reads a parameter, and a strict parameter parser would
      # refuse real clients for no gain — the same call the chunk-extension
      # grammar makes.
      assert H1Grammar.transfer_codings("chunked;q=1") == {:ok, ["chunked"]}
      assert H1Grammar.transfer_codings("gzip ; x=1, chunked") == {:ok, ["gzip", "chunked"]}
    end

    test "an empty list element is a parse error, not ignorable whitespace" do
      # F2: `,chunked` used to read as plain `chunked` because only the LAST
      # element was inspected. We framed the body as chunked and forwarded the
      # field unchanged, so a hop that reads it the other way saw an unframed
      # body.
      assert H1Grammar.transfer_codings(",chunked") == :error
      assert H1Grammar.transfer_codings("chunked,") == :error
      assert H1Grammar.transfer_codings("gzip,,chunked") == :error
      assert H1Grammar.transfer_codings(" , ") == :error
      assert H1Grammar.transfer_codings("") == :error
    end

    test "a comma inside a quoted transfer-parameter does not split the list" do
      # RFC 9112 §7 allows a transfer-parameter value to be a quoted-string,
      # and qdtext includes `,`. Splitting on every comma tore `x="a,b"` into
      # elements that are not codings and refused a list the ABNF permits
      # (400 request-side, 502 response-side).
      assert H1Grammar.transfer_codings(~s(gzip;x="a,b", chunked)) ==
               {:ok, ["gzip", "chunked"]}

      assert H1Grammar.transfer_codings(~s(chunked;x="a\\"b,c")) == {:ok, ["chunked"]}
    end

    test "an unterminated quoted string is a parse error" do
      assert H1Grammar.transfer_codings(~s(gzip;x="a, chunked)) == :error
    end

    test "a coding name that is not a token is a parse error" do
      assert H1Grammar.transfer_codings("chunked\v") == :error
      assert H1Grammar.transfer_codings("chunked\f") == :error
      assert H1Grammar.transfer_codings("chunked\r") == :error
      assert H1Grammar.transfer_codings("chunked chunked") == :error
      assert H1Grammar.transfer_codings("chunked/1") == :error
      assert H1Grammar.transfer_codings(nil) == :error
    end
  end

  describe "chunked_coding/1 and chunked_final?/1" do
    test "classifies where chunked sits in the list" do
      assert H1Grammar.chunked_coding("chunked") == :final
      assert H1Grammar.chunked_coding("gzip, chunked") == :final
      assert H1Grammar.chunked_coding("chunked, gzip") == :non_final
      assert H1Grammar.chunked_coding("chunked, chunked") == :non_final
      assert H1Grammar.chunked_coding("gzip") == :absent
      assert H1Grammar.chunked_coding(",chunked") == :error

      assert H1Grammar.chunked_final?("gzip, chunked")
      refute H1Grammar.chunked_final?("chunked, gzip")
      refute H1Grammar.chunked_final?(",chunked")
    end
  end

  describe "content_length_value/1" do
    test "accepts 1*DIGIT surrounded by OWS and nothing else" do
      assert H1Grammar.content_length_value("0") == {:ok, 0}
      assert H1Grammar.content_length_value("5") == {:ok, 5}
      assert H1Grammar.content_length_value(" 5\t") == {:ok, 5}
    end

    test "refuses what a lenient hop would read as a length anyway" do
      # `Integer.parse/1` reads every one of these as 5, and `String.trim/1`
      # strips the NBSP — the two hops then disagree about where the body ends.
      for v <- ["+5", "-5", "5xyz", "5, 10", "5\u00A0", "", " ", nil] do
        assert H1Grammar.content_length_value(v) == :error,
               "expected #{inspect(v)} to be refused"
      end
    end

    test "refuses a length no 64-bit signed integer holds" do
      # The value is forwarded as written. A next hop that parses it into a
      # 64-bit integer without an overflow check reads 2^64 + 5 as 5, and the
      # rest of the body becomes a request we never saw.
      assert H1Grammar.content_length_value("9223372036854775807") ==
               {:ok, 9_223_372_036_854_775_807}

      for v <- ["9223372036854775808", "18446744073709551621", String.duplicate("9", 4_000)] do
        assert H1Grammar.content_length_value(v) == :error,
               "expected #{String.slice(v, 0, 24)} to be refused"
      end
    end
  end

  describe "version_token/1" do
    test "returns the RAW version token" do
      # The raw bytes are the only place the difference still exists:
      # `:erlang.decode_packet` hands `HTTP/01.01` and `HTTP/1.1` back as the
      # same `{1, 1}` tuple.
      assert H1Grammar.version_token("GET / HTTP/1.1\r\n") == "HTTP/1.1"
      assert H1Grammar.version_token("GET / HTTP/01.01\r\n") == "HTTP/01.01"
      assert H1Grammar.version_token("GET /a?b=c HTTP/1.32") == "HTTP/1.32"
      assert H1Grammar.version_token("POST http://h/x HTTP/1.0\r\n") == "HTTP/1.0"
      assert H1Grammar.version_token("OPTIONS * HTTP/1.1\r\n") == "HTTP/1.1"
    end

    test "nil when the line has no version component" do
      assert H1Grammar.version_token("GET /\r\n") == nil
      assert H1Grammar.version_token("GET  / HTTP/1.1\r\n") == nil
      assert H1Grammar.version_token("") == nil
      assert H1Grammar.version_token(nil) == nil
    end
  end

  describe "request_target/1" do
    test "returns the target as written, whatever its form" do
      assert H1Grammar.request_target("GET /a?b=c HTTP/1.1") == "/a?b=c"

      assert H1Grammar.request_target("GET http://h.example/a HTTP/1.1\r\n") ==
               "http://h.example/a"

      assert H1Grammar.request_target("OPTIONS * HTTP/1.1") == "*"
    end

    test "is nil when the line does not have three components" do
      assert H1Grammar.request_target("GET /") == nil
      assert H1Grammar.request_target("GET / a HTTP/1.1") == nil
      assert H1Grammar.request_target(nil) == nil
    end
  end

  describe "served_request_target?/1" do
    test "admits origin-form, `*` and http(s) absolute-form" do
      assert H1Grammar.served_request_target?("/")
      assert H1Grammar.served_request_target?("/a?b=c")
      assert H1Grammar.served_request_target?("*")
      assert H1Grammar.served_request_target?("http://h.example/a")
      assert H1Grammar.served_request_target?("https://h.example/a")
    end

    test "refuses every other form" do
      refute H1Grammar.served_request_target?("ws://h.example/a")
      refute H1Grammar.served_request_target?("HTTP://h.example/a")
      refute H1Grammar.served_request_target?("h.example:80")
      refute H1Grammar.served_request_target?("a")
      refute H1Grammar.served_request_target?("")
      refute H1Grammar.served_request_target?(nil)
    end
  end

  describe "ambiguous_path?/1" do
    test "refuses a path an upstream may read as another one" do
      for target <- [
            "/x/../admin",
            "/admin/./u",
            "/admin/..",
            "/.",
            "/%2e%2e/admin",
            "/%2E/admin",
            "/x%2F..%2Fadmin",
            "/x%2f.%2fadmin",
            "/public/..;/admin",
            "/public/.;x=1/admin",
            "/a\\b",
            "/a%5cb",
            "/a%00b",
            "/%%5Cb",
            "/admin#",
            "/a?b#c",
            "http://h.example/x/../admin"
          ] do
        assert H1Grammar.ambiguous_path?(target), target
      end
    end

    test "admits ordinary paths, escapes, an encoded slash and anything in the query" do
      for target <- [
            "/",
            "/admin/users",
            "/%61dmin",
            "/a%7Eb",
            "/a%2Fb",
            "/a%20b",
            "/caf%C3%A9",
            "/a..b/.c/d.",
            "/x;p=1/y",
            "/..x;/y",
            "//admin",
            "/%Z1",
            "/a?next=/x/../y&v=%5C",
            "*",
            "http://h.example",
            "http://h.example/a/b"
          ] do
        refute H1Grammar.ambiguous_path?(target), target
      end

      refute H1Grammar.ambiguous_path?(nil)
    end
  end

  describe "normalize_target/1" do
    test "decodes escaped unreserved characters of the path, and nothing else" do
      for {target, normalized} <- [
            {"/%7Euser/", "/~user/"},
            {"/%61dmin", "/admin"},
            {"/%2D%2e%5F%7e", "/-._~"},
            {"/%2E%2E/admin", "/../admin"},
            {"/a%2Fb%20c%C3%A9%5C", "/a%2Fb%20c%C3%A9%5C"},
            {"/%61?x=%61", "/a?x=%61"},
            {"/%Z%61dmin", "/%Zadmin"},
            {"/%6", "/%6"},
            {"http://h.example:80/%61?q", "http://h.example:80/a?q"},
            {"http://h%61.example", "http://h%61.example"},
            {"*", "*"},
            {"/plain", "/plain"}
          ] do
        assert H1Grammar.normalize_target(target) == normalized, target
      end
    end
  end

  describe "forbidden_trailer_field?/1" do
    # One list, two answers: `H1ChunkedDecoder` REFUSES a message carrying one
    # of these in a trailer section (the H1 -> H1 path replays raw bytes, so
    # there is nothing to drop the field into), while `Bridge.TrailerTranslator`
    # STRIPS it (that path is rewriting the section into the other protocol).
    # Both read the set from here so they cannot drift.
    test "names every field RFC 9110 §6.5.1 forbids in a trailer, and the proxy's own headers" do
      assert H1Grammar.forbidden_trailer_fields() == ~w(content-length transfer-encoding host
             trailer te authorization proxy-authorization content-encoding content-type
             content-range alternera-depth alternera-draft alternera-ran)
    end

    test "refuses each forbidden field, case-insensitively" do
      for field <- H1Grammar.forbidden_trailer_fields(),
          spelling <- [field, String.upcase(field), String.capitalize(field)] do
        assert H1Grammar.forbidden_trailer_field?("#{spelling}: v"),
               "expected #{inspect(spelling)} to be forbidden in a trailer"
      end
    end

    test "tolerates optional whitespace before the colon" do
      # `invalid_field_line?/1` refuses the line for the space anyway; this only
      # asserts the identity check is not fooled into reading a different name.
      assert H1Grammar.forbidden_trailer_field?("Content-Length\t: 5")
      assert H1Grammar.forbidden_trailer_field?("  transfer-encoding : chunked")
    end

    test "allows the trailers a real client actually sends" do
      for line <- ["X-Checksum: abc", "grpc-status: 0", "grpc-message: ok", "Expires: 0"] do
        refute H1Grammar.forbidden_trailer_field?(line),
               "expected #{inspect(line)} to be allowed in a trailer"
      end
    end

    test "a colon-less line is not this function's business" do
      # `Http1Head.invalid_field_line?/1` owns that refusal; answering `true`
      # here would report the wrong reason for the failure.
      refute H1Grammar.forbidden_trailer_field?("Content-Length")
      refute H1Grammar.forbidden_trailer_field?("")
    end

    test "ignores a forbidden name appearing in the VALUE" do
      refute H1Grammar.forbidden_trailer_field?("X-Note: content-length is a header")
    end

    test "non-binary input is not forbidden" do
      refute H1Grammar.forbidden_trailer_field?(nil)
      refute H1Grammar.forbidden_trailer_field?(:content_length)
    end
  end

  describe "connect_host?/1" do
    test "accepts DNS names and IP literals" do
      assert H1Grammar.connect_host?("example.com")
      assert H1Grammar.connect_host?("Example.COM")
      assert H1Grammar.connect_host?("mq-eu-central-1.eu1.platform.example.com")
      assert H1Grammar.connect_host?("under_score.example.com")
      assert H1Grammar.connect_host?("example.com.")
      assert H1Grammar.connect_host?("localhost")
      assert H1Grammar.connect_host?("xn--bcher-kva.example")
      assert H1Grammar.connect_host?("127.0.0.1")
      # An IPv6 literal arrives with its brackets already peeled.
      assert H1Grammar.connect_host?("::1")
      assert H1Grammar.connect_host?("2001:db8::8a2e:370:7334")
    end

    test "refuses bytes no hostname carries" do
      # Not valid UTF-8: `String.to_charlist/1` raises on it, which is what
      # took the certificate manager down.
      refute H1Grammar.connect_host?(<<0xFF, ".a.b.c">>)
      refute H1Grammar.connect_host?("bücher.example")
      refute H1Grammar.connect_host?("a b.example")
      refute H1Grammar.connect_host?("a\0b.example")
      refute H1Grammar.connect_host?("a\r\nb.example")
      refute H1Grammar.connect_host?("user@example.com")
      refute H1Grammar.connect_host?("example.com/path")
      refute H1Grammar.connect_host?("*.example.com")
      refute H1Grammar.connect_host?("fe80::1%eth0")
      refute H1Grammar.connect_host?("not:an:address")
    end

    test "refuses empty, dots-only, overlong and non-binary input" do
      refute H1Grammar.connect_host?("")
      refute H1Grammar.connect_host?(".")
      refute H1Grammar.connect_host?("..")
      refute H1Grammar.connect_host?(String.duplicate("a", 254))
      assert H1Grammar.connect_host?(String.duplicate("a", 253))
      refute H1Grammar.connect_host?(nil)
      refute H1Grammar.connect_host?(~c"example.com")
    end
  end
end
