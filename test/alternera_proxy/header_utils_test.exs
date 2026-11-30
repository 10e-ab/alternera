defmodule AlterneraProxy.HeaderUtilsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.HeaderUtils

  describe "get_header_case_insensitive/2" do
    test "returns nil when headers is nil" do
      assert HeaderUtils.get_header_case_insensitive(nil, "content-type") == nil
    end

    test "finds header in map with exact case match" do
      headers = %{"Content-Type" => "text/html"}
      assert HeaderUtils.get_header_case_insensitive(headers, "Content-Type") == "text/html"
    end

    test "finds header in map case-insensitively" do
      headers = %{"Content-Type" => "text/html"}
      assert HeaderUtils.get_header_case_insensitive(headers, "content-type") == "text/html"
      assert HeaderUtils.get_header_case_insensitive(headers, "CONTENT-TYPE") == "text/html"
      assert HeaderUtils.get_header_case_insensitive(headers, "cOnTeNt-TyPe") == "text/html"
    end

    test "finds header in list with exact case match" do
      headers = [{"Content-Type", "text/html"}]
      assert HeaderUtils.get_header_case_insensitive(headers, "Content-Type") == "text/html"
    end

    test "finds header in list case-insensitively" do
      headers = [{"Content-Type", "text/html"}]
      assert HeaderUtils.get_header_case_insensitive(headers, "content-type") == "text/html"
      assert HeaderUtils.get_header_case_insensitive(headers, "CONTENT-TYPE") == "text/html"
    end

    test "returns nil when header is not found in map" do
      headers = %{"Content-Type" => "text/html"}
      assert HeaderUtils.get_header_case_insensitive(headers, "x-custom") == nil
    end

    test "returns nil when header is not found in list" do
      headers = [{"Content-Type", "text/html"}]
      assert HeaderUtils.get_header_case_insensitive(headers, "x-custom") == nil
    end

    test "returns nil for empty map" do
      assert HeaderUtils.get_header_case_insensitive(%{}, "content-type") == nil
    end

    test "returns nil for empty list" do
      assert HeaderUtils.get_header_case_insensitive([], "content-type") == nil
    end

    test "converts atom keys to strings for comparison" do
      headers = %{:"Content-Type" => "text/html"}
      assert HeaderUtils.get_header_case_insensitive(headers, "content-type") == "text/html"
    end

    test "converts atom values to strings" do
      headers = %{"content-type" => :html}
      assert HeaderUtils.get_header_case_insensitive(headers, "content-type") == "html"
    end

    test "handles mixed case keys in map" do
      headers = %{
        "X-Request-Id" => "abc123",
        "content-type" => "application/json",
        "AUTHORIZATION" => "Bearer token"
      }

      assert HeaderUtils.get_header_case_insensitive(headers, "x-request-id") == "abc123"

      assert HeaderUtils.get_header_case_insensitive(headers, "Content-Type") ==
               "application/json"

      assert HeaderUtils.get_header_case_insensitive(headers, "authorization") == "Bearer token"
    end

    test "handles mixed case keys in list" do
      headers = [
        {"X-Request-Id", "abc123"},
        {"content-type", "application/json"},
        {"AUTHORIZATION", "Bearer token"}
      ]

      assert HeaderUtils.get_header_case_insensitive(headers, "x-request-id") == "abc123"

      assert HeaderUtils.get_header_case_insensitive(headers, "Content-Type") ==
               "application/json"

      assert HeaderUtils.get_header_case_insensitive(headers, "authorization") == "Bearer token"
    end

    test "returns first match when duplicates exist in list" do
      headers = [
        {"x-custom", "first"},
        {"X-Custom", "second"}
      ]

      assert HeaderUtils.get_header_case_insensitive(headers, "x-custom") == "first"
    end

    test "converts integer values to strings" do
      headers = %{"content-length" => 42}
      assert HeaderUtils.get_header_case_insensitive(headers, "content-length") == "42"
    end
  end

  # The fast forms must give `String`'s answer for every binary: the proxy
  # compares header names and values through them.
  describe "downcase/1, downcase_ascii/1 and trim/1" do
    @samples [
      "",
      "a",
      "A",
      "host",
      "Host",
      "content-type",
      "Content-Type",
      "PROXY-AUTHORIZATION",
      "x-eight-b",
      "x-EIGHT-bytes-and-more",
      "aaaaaaaaZ",
      "aaaaaaaaaaaaaaaaaÅ",
      "ÅÄÖ-header",
      "Straße",
      "İ",
      " padded ",
      "\tpadded\r\n",
      "trailing\u00A0",
      "\u00A0leading",
      <<255, 65, 66>>,
      <<65, 66, 255>>
    ]

    test "agree with String on the samples" do
      for text <- @samples do
        assert HeaderUtils.downcase(text) == String.downcase(text)
        assert HeaderUtils.downcase_ascii(text) == String.downcase(text, :ascii)
        assert HeaderUtils.trim(text) == String.trim(text)
      end
    end

    test "agree with String on generated binaries" do
      :rand.seed(:exsss, {1, 2, 3})

      bytes =
        Enum.concat([?a..?z, ?A..?Z, ?0..?9, [?-, ?_, 32, 9, 10, 0xC3, 0x85, 0xC2, 0xA0, 255]])

      for _ <- 1..20_000 do
        length = :rand.uniform(26) - 1
        text = for _ <- 1..length//1, into: <<>>, do: <<Enum.random(bytes)>>

        assert HeaderUtils.downcase(text) == String.downcase(text)
        assert HeaderUtils.downcase_ascii(text) == String.downcase(text, :ascii)
        assert HeaderUtils.trim(text) == String.trim(text)
      end
    end

    test "a text already in lower case comes back as it is" do
      text = "content-length"
      assert :erts_debug.same(HeaderUtils.downcase(text), text)
      assert :erts_debug.same(HeaderUtils.downcase_ascii(text), text)
    end
  end

  describe "name?/2" do
    test "compares a name in any case with a lower-case name" do
      assert HeaderUtils.name?("Content-Length", "content-length")
      assert HeaderUtils.name?("content-length", "content-length")
      refute HeaderUtils.name?("Content-Lengths", "content-length")
      refute HeaderUtils.name?("Content-Lengtn", "content-length")
    end
  end

  describe "compiled patterns" do
    test "split and match as the text they were compiled from" do
      block = "Host: a\r\nAccept: */*\r\n"

      assert :binary.split(block, HeaderUtils.crlf(), [:global]) ==
               :binary.split(block, "\r\n", [:global])

      assert :binary.split("Host: a:1", HeaderUtils.colon()) == :binary.split("Host: a:1", ":")

      assert :binary.split("a, b,c", HeaderUtils.comma(), [:global]) ==
               String.split("a, b,c", ",")
    end

    test "a named pattern is compiled once" do
      first = HeaderUtils.pattern(:header_utils_test_pattern, ["x", "y"])
      assert HeaderUtils.pattern(:header_utils_test_pattern, ["x", "y"]) == first
      assert :binary.match("abxc", first) == {2, 1}
    end
  end
end
