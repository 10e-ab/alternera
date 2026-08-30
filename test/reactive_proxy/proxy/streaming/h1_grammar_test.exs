defmodule ReactiveProxy.Proxy.Streaming.H1GrammarTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H1Grammar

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
end
