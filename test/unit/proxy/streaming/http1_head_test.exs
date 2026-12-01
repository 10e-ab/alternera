defmodule AlterneraProxy.Proxy.Streaming.Http1HeadTest do
  @moduledoc """
  The head grammar is shared so that the auth peek and the serving path can
  never disagree about which bytes are servable. These tests pin the
  grammar itself; the two callers' own suites pin that they use it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.Http1Head

  describe "malformed_first_line?/1" do
    test "a complete, versioned request line is fine" do
      refute Http1Head.malformed_first_line?("GET /x HTTP/1.1\r\nHost: a\r\n\r\n")
    end

    test "an incomplete first line is awaited, not condemned" do
      refute Http1Head.malformed_first_line?("GET /x HTTP/1")
      refute Http1Head.malformed_first_line?("")
    end

    test "a version-less request line can never parse" do
      # :erlang.decode_packet accepts this as HTTP/0.9 and then waits for
      # headers the client will never send.
      assert Http1Head.malformed_first_line?("GET /x\r\n")
    end

    test "a bare-LF line terminator can never parse" do
      # Head reading splits on CRLFCRLF everywhere in this stack, so an
      # LF-only head never completes no matter how many bytes arrive.
      assert Http1Head.malformed_first_line?("GET /x HTTP/1.1\nHost: a\n\n")
    end

    test "a leading LF is malformed" do
      assert Http1Head.malformed_first_line?("\nGET /x HTTP/1.1\r\n")
    end

    test "a lone CR without an LF is still incomplete" do
      refute Http1Head.malformed_first_line?("GET /x HTTP/1.1\r")
    end
  end

  describe "parse_headers/1" do
    test "downcases keys and trims values" do
      assert Http1Head.parse_headers("Host:  x.example \r\nPROXY-Authorization: Basic zz") ==
               [{"host", "x.example"}, {"proxy-authorization", "Basic zz"}]
    end

    test "drops lines without a colon rather than failing" do
      assert Http1Head.parse_headers("Host: x\r\ngarbage\r\nAccept: */*") ==
               [{"host", "x"}, {"accept", "*/*"}]
    end

    test "keeps colons inside the value" do
      assert Http1Head.parse_headers("Host: x.example:8443") == [{"host", "x.example:8443"}]
    end
  end

  describe "parse_header_lines_with_case/1" do
    test "gives parse_header_lines/1's list and each name's spelling, first one winning" do
      lines = ["Content-Type: a", "garbage", "X-Dup: 1", "x-DUP: 2", "accept: */*"]

      assert {headers, case_map} = Http1Head.parse_header_lines_with_case(lines)
      assert headers == Http1Head.parse_header_lines(lines)

      assert case_map == %{
               "content-type" => "Content-Type",
               "x-dup" => "X-Dup",
               "accept" => "accept"
             }
    end
  end

  describe "http_versioned_request_line?/1" do
    test "requires the version token" do
      assert Http1Head.http_versioned_request_line?("GET /x HTTP/1.1")
      refute Http1Head.http_versioned_request_line?("GET /x")
      refute Http1Head.http_versioned_request_line?("GET")
    end
  end

  describe "field-value trimming is OWS, not Unicode" do
    test "a non-breaking space is NOT stripped from a field value" do
      # `String.trim/1` strips U+00A0. That made `Content-Length: 5\u00A0`
      # frame as the clean number 5 here while the raw bytes went to the next
      # hop untouched — the two then disagree about where the body ends on a
      # pooled keep-alive connection, which is request smuggling.
      assert Http1Head.parse_headers("Content-Length: 5\xC2\xA0") ==
               [{"content-length", "5\xC2\xA0"}]
    end

    test "SP and HTAB around a value are still stripped" do
      assert Http1Head.parse_headers("Host: \t x.example \t") == [{"host", "x.example"}]
    end
  end

  describe "head_too_large_kind/1" do
    test "a request line that ended inside the cap means the FIELDS grew" do
      assert Http1Head.head_too_large_kind("GET / HTTP/1.1\r\nA: b\r\n") == :header_fields
    end

    test "no line ending at all is an over-long request line" do
      assert Http1Head.head_too_large_kind(String.duplicate("a", 100)) == :request_line
    end

    test "a request line longer than the cap is an over-long request line" do
      # Both doors used to classify this differently: one looked for a CRLF
      # anywhere (431), the other required it inside the cap (400).
      oversized = String.duplicate("a", Http1Head.max_head_bytes() + 10) <> "\r\n"
      assert Http1Head.head_too_large_kind(oversized) == :request_line
    end
  end

  describe "asterisk_form_misuse?/2" do
    test "asterisk-form is only defined for OPTIONS" do
      refute Http1Head.asterisk_form_misuse?("OPTIONS", "*")
      # `:erlang.decode_packet` hands the reverse door an atom for methods it
      # knows — both doors share this predicate precisely so that difference
      # cannot become a behaviour difference.
      refute Http1Head.asterisk_form_misuse?(:OPTIONS, "*")
      assert Http1Head.asterisk_form_misuse?("GET", "*")
      assert Http1Head.asterisk_form_misuse?(:GET, "*")
    end

    test "an ordinary target is never asterisk-form misuse" do
      refute Http1Head.asterisk_form_misuse?("GET", "/x")
      refute Http1Head.asterisk_form_misuse?(:GET, "/x")
    end
  end
end
