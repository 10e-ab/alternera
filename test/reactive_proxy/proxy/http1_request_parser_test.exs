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

  describe "feed/2 — error handling" do
    test "errors gracefully on malformed input" do
      assert {:error, _reason} =
               Http1RequestParser.feed(Http1RequestParser.new(), "this is not http\r\n\r\n")
    end
  end
end
