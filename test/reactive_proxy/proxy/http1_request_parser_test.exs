defmodule ReactiveProxy.Proxy.Http1RequestParserTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.Http1RequestParser

  describe "feed/2 — simple GET" do
    test "parses minimal GET, preserves raw bytes" do
      raw = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.method == :GET
      assert parsed.path == "/"
      assert parsed.http_version == {1, 1}
      assert parsed.host == "example.com"
      assert parsed.raw_request_line <> parsed.raw_headers == raw
    end

    test "preserves header case in raw_headers" do
      raw =
        "GET / HTTP/1.1\r\nHost: example.com\r\nX-Mixed-Case: Value\r\nUSER-AGENT: x\r\n\r\n"

      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.raw_headers =~ "X-Mixed-Case: Value"
      assert parsed.raw_headers =~ "USER-AGENT: x"
    end

    test "parses HTTP/1.0" do
      raw = "GET / HTTP/1.0\r\nHost: x\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.http_version == {1, 0}
    end
  end

  describe "feed/2 — body framing" do
    test "Content-Length body is detected via body_framing/1" do
      raw = "POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.content_length == 5
      assert parsed.transfer_encoding == :identity
      assert Http1RequestParser.body_framing(parsed) == {:length, 5}
    end

    test "Transfer-Encoding: chunked is detected" do
      raw = "POST /x HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.transfer_encoding == :chunked
      assert Http1RequestParser.body_framing(parsed) == :chunked
    end

    test "no body for GET with no Content-Length" do
      raw = "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert Http1RequestParser.body_framing(parsed) == :no_body
    end
  end

  describe "feed/2 — incomplete and pipelining" do
    test "returns :incomplete when bytes are short of the request boundary" do
      partial = "GET / HTTP/1.1\r\nHost: x\r\n"

      assert {:incomplete, _parser} =
               Http1RequestParser.feed(Http1RequestParser.new(), partial)
    end

    test "returns rest_bytes when extra bytes follow the request" do
      raw =
        "GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /next HTTP/1.1\r\nHost: x\r\n\r\n"

      assert {:complete, _parsed, rest} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert rest == "GET /next HTTP/1.1\r\nHost: x\r\n\r\n"
    end

    test "incremental feeding works across multiple calls" do
      part1 = "GET / HTTP/1.1\r\nHost: "
      part2 = "example.com\r\n\r\n"
      assert {:incomplete, parser} = Http1RequestParser.feed(Http1RequestParser.new(), part1)
      assert {:complete, parsed, ""} = Http1RequestParser.feed(parser, part2)
      assert parsed.host == "example.com"
    end
  end

  describe "feed/2 — Connection token safety (no atom creation from wire data)" do
    test "known Connection tokens map to atoms" do
      raw = "GET / HTTP/1.1\r\nHost: x\r\nConnection: Close\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.connection_tokens == [:close]

      raw = "GET / HTTP/1.0\r\nHost: x\r\nConnection: Keep-Alive\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.connection_tokens == [:"keep-alive"]

      raw = "GET / HTTP/1.1\r\nHost: x\r\nConnection: Upgrade, HTTP2-Settings\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.connection_tokens == [:upgrade, :"http2-settings"]

      raw = "GET / HTTP/1.1\r\nHost: x\r\nConnection: TE, trailers\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.connection_tokens == [:te, :trailers]
    end

    test "unknown Connection tokens do NOT create atoms" do
      # Unique-per-run token: if the parser ever calls String.to_atom on it,
      # the to_existing_atom probe below would succeed instead of raising.
      token =
        "x-no-such-atom-#{System.unique_integer([:positive])}-#{:erlang.unique_integer([:positive])}"

      raw = "GET / HTTP/1.1\r\nHost: x\r\nConnection: close, #{String.upcase(token)}\r\n\r\n"

      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)

      # Known token still detected; unknown token kept as a downcased binary.
      assert :close in parsed.connection_tokens
      assert token in parsed.connection_tokens

      assert_raise ArgumentError, fn -> String.to_existing_atom(token) end
    end

    test "unknown HTTP methods do NOT create atoms" do
      method = "XNOATOM#{System.unique_integer([:positive])}"
      raw = "#{method} / HTTP/1.1\r\nHost: x\r\n\r\n"

      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.method == method

      assert_raise ArgumentError, fn -> String.to_existing_atom(method) end
    end

    test "empty Connection tokens are dropped" do
      raw = "GET / HTTP/1.1\r\nHost: x\r\nConnection: close,, ,keep-alive\r\n\r\n"
      assert {:complete, parsed, ""} = Http1RequestParser.feed(Http1RequestParser.new(), raw)
      assert parsed.connection_tokens == [:close, :"keep-alive"]
    end
  end

  describe "feed/2 — error handling" do
    test "errors gracefully on malformed input" do
      assert {:error, _reason} =
               Http1RequestParser.feed(Http1RequestParser.new(), "this is not http\r\n\r\n")
    end
  end
end
