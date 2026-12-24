defmodule Alternera.Proxy.Streaming.Bridge.TrailerTranslatorTest do
  @moduledoc """
  Contract test for `Alternera.Proxy.Streaming.Bridge.TrailerTranslator`
  (feature 024 T020).

  Translator does not exist yet (T023 lands the implementation). Test fails
  to compile until then.
  """

  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.Bridge.TrailerTranslator
  alias Alternera.Proxy.Streaming.H1ChunkedDecoder

  describe "h2_trailers_to_chunked/1" do
    test "passes through verbatim trailer fields" do
      h2_trailers = [{"grpc-status", "0"}, {"grpc-message", "OK"}]
      assert TrailerTranslator.h2_trailers_to_chunked(h2_trailers) == h2_trailers
    end

    test "drops hop-by-hop trailer fields per RFC 7230 §6.1" do
      h2_trailers = [
        {"grpc-status", "0"},
        {"transfer-encoding", "should-not-survive"},
        {"connection", "should-not-survive"},
        {"te", "trailers"},
        {"x-keep", "yes"}
      ]

      out = TrailerTranslator.h2_trailers_to_chunked(h2_trailers)
      header_names = Enum.map(out, fn {k, _} -> k end)

      refute "transfer-encoding" in header_names
      refute "connection" in header_names
      refute "te" in header_names
      assert {"grpc-status", "0"} in out
      assert {"x-keep", "yes"} in out
    end

    test "drops pseudo-headers (RFC 7540 §8.1.3 forbids them in trailers)" do
      # A buggy/adversarial upstream emitting `:status` in a trailing HEADERS
      # frame must not surface as a literal `":status"` H1 trailer line.
      h2_trailers = [{":status", "200"}, {":method", "GET"}, {"grpc-status", "0"}]
      out = TrailerTranslator.h2_trailers_to_chunked(h2_trailers)

      refute Enum.any?(out, fn {k, _} -> String.starts_with?(k, ":") end)
      assert out == [{"grpc-status", "0"}]
    end

    test "drops trailer values/names with CR/LF/NUL (chunked-trailer injection)" do
      h2_trailers = [
        {"x-timing", "42\r\nX-Injected: evil"},
        {"x-bad\r\nname", "v"},
        {"grpc-status", "0"}
      ]

      out = TrailerTranslator.h2_trailers_to_chunked(h2_trailers)
      assert out == [{"grpc-status", "0"}]
    end
  end

  describe "chunked_trailers_to_h2/1" do
    test "passes through verbatim trailer fields" do
      h1_trailers = [{"x-foo", "1"}, {"x-bar", "2"}]
      assert TrailerTranslator.chunked_trailers_to_h2(h1_trailers) == h1_trailers
    end

    test "drops hop-by-hop trailer fields" do
      h1_trailers = [
        {"transfer-encoding", "should-not-survive"},
        {"connection", "should-not-survive"},
        {"x-keep", "yes"}
      ]

      out = TrailerTranslator.chunked_trailers_to_h2(h1_trailers)
      assert out == [{"x-keep", "yes"}]
    end

    test "a trailer section's names reach HPACK lower case (H2 requires lowercase)" do
      # The names are lower-cased once, where the section is parsed
      # (`H1ChunkedDecoder`), and the translator takes them as they are.
      wire = "0\r\nX-Mixed-Case: value\r\nGrpc-Status: 0\r\n\r\n"

      assert {:done, _consumed, _leftover, h1_trailers} =
               H1ChunkedDecoder.feed(H1ChunkedDecoder.new(), wire)

      out = TrailerTranslator.chunked_trailers_to_h2(h1_trailers)
      assert {"x-mixed-case", "value"} in out
      assert {"grpc-status", "0"} in out
    end

    test "drops pseudo-headers from H1 trailers (symmetry with the H2→H1 path)" do
      h1_trailers = [{":status", "200"}, {"x-keep", "yes"}]
      out = TrailerTranslator.chunked_trailers_to_h2(h1_trailers)
      assert out == [{"x-keep", "yes"}]
    end

    test "drops H1 trailer values/names with CR/LF/NUL before HPACK" do
      h1_trailers = [{"x-evil", "a\r\nx: y"}, {"x-bad\nname", "v"}, {"x-keep", "yes"}]
      out = TrailerTranslator.chunked_trailers_to_h2(h1_trailers)
      assert out == [{"x-keep", "yes"}]
    end

    test "strips RFC 7230 §4.1.2 forbidden trailer fields (framing/routing/auth)" do
      h1_trailers = [
        {"content-length", "5"},
        {"host", "x"},
        {"authorization", "Bearer x"},
        {"content-type", "application/grpc"},
        {"content-range", "bytes 0-1/2"},
        {"grpc-status", "0"}
      ]

      out = TrailerTranslator.chunked_trailers_to_h2(h1_trailers)
      assert out == [{"grpc-status", "0"}]
    end
  end

  describe "h2_trailers_to_chunked/1 — forbidden trailer fields" do
    test "strips content-length (chunked-trailer framing desync) and keeps grpc trailers" do
      # `content-length` serialized into the H1 chunked trailer block lets a
      # lenient downstream re-derive framing from the trailer — a desync vector.
      h2_trailers = [{"grpc-status", "0"}, {"content-length", "0"}, {"host", "x"}]
      out = TrailerTranslator.h2_trailers_to_chunked(h2_trailers)
      assert out == [{"grpc-status", "0"}]
    end
  end
end
