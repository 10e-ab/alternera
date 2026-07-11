defmodule ReactiveProxy.Proxy.Streaming.SpyInjectionTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.SpyInjection

  describe "build_header_lines/4 — CRLF sanitization (response-splitting guard)" do
    test "strips CR/LF from a failure reason so it cannot inject header lines" do
      # A failed body assertion can embed raw upstream response bytes in its
      # reason. If those bytes contain CRLF, an unsanitized value spliced into
      # the raw HTTP/1.1 head would split the header section (response
      # splitting). The value must be neutralized while preserving content.
      spy_info = %{test_id: "t-1"}

      results = %{
        assertions: [
          %{passed: false, reason: "bad body\r\nX-Injected: evil\r\n\r\n<html>injected</html>"}
        ]
      }

      lines = SpyInjection.build_header_lines(spy_info, :failure, results, nil)

      {_, reason} =
        Enum.find(lines, fn {k, _} -> k == "reactive-proxy-test-failure-reason" end)

      refute reason =~ "\r", "CR must be stripped from the failure reason"
      refute reason =~ "\n", "LF must be stripped from the failure reason"
      # Content is preserved (just flattened to a single header line).
      assert reason =~ "X-Injected: evil"
    end

    test "leaves clean values intact" do
      lines =
        SpyInjection.build_header_lines(%{test_id: "t-2"}, :success, %{assertions: []}, "7")

      assert {"reactive-proxy-test-result", "success"} in lines
      assert {"reactive-proxy-test-seq", "7"} in lines
      assert {"reactive-proxy-test-executed", "true"} in lines
    end
  end

  describe "decode_body_for_eval/3 — spy body assertions see the DECODED body (W7.1)" do
    defp gzip(bin), do: :zlib.gzip(bin)

    test "gzip response body is decompressed before evaluation" do
      body = "hello spy body"
      headers = [{":status", "200"}, {"content-type", "text/plain"}, {"content-encoding", "gzip"}]

      assert SpyInjection.decode_body_for_eval(gzip(body), headers, nil) == body
    end

    test "Content-Encoding lookup is case-insensitive (name and value)" do
      body = "MiXeD cAsE"
      headers = [{"Content-Encoding", "GZIP"}]

      assert SpyInjection.decode_body_for_eval(gzip(body), headers, nil) == body
    end

    test "identity / absent Content-Encoding passes the body through untouched" do
      assert SpyInjection.decode_body_for_eval("plain", [], nil) == "plain"

      assert SpyInjection.decode_body_for_eval("plain", [{"content-encoding", "identity"}], nil) ==
               "plain"
    end

    test "unknown or multi encodings skip decoding (evaluate against empty, never compressed bytes)" do
      body = gzip("secret")

      # Comma-multi value in one header.
      assert SpyInjection.decode_body_for_eval(body, [{"content-encoding", "br, gzip"}], nil) ==
               <<>>

      # Unknown coding.
      assert SpyInjection.decode_body_for_eval(body, [{"content-encoding", "lzma"}], nil) == <<>>

      # Repeated Content-Encoding headers (layered codings).
      assert SpyInjection.decode_body_for_eval(
               body,
               [{"content-encoding", "gzip"}, {"Content-Encoding", "gzip"}],
               nil
             ) == <<>>
    end

    test "corrupt compressed body skips decoding instead of crashing" do
      headers = [{"content-encoding", "gzip"}]
      assert SpyInjection.decode_body_for_eval("not gzip at all", headers, nil) == <<>>
    end

    test "decompression bomb over the eval cap is dropped, not inflated unbounded" do
      # ~5 MB decoded from a few KB wire — far above any body_inspect cap.
      bomb = gzip(:binary.copy("a", 5_000_000))
      headers = [{"content-encoding", "gzip"}]

      assert SpyInjection.decode_body_for_eval(bomb, headers, nil) == <<>>
    end

    test "empty body short-circuits" do
      assert SpyInjection.decode_body_for_eval(<<>>, [{"content-encoding", "gzip"}], nil) == <<>>
    end
  end

  describe "evaluate/4 — a crashed evaluation must not report success (W7.10)" do
    test "evaluation crash returns :failure with a reason, never a false success" do
      # A non-map spy_info raises BadMapError inside the evaluation body —
      # standing in for any TestExecutor/Evaluator crash. Pre-fix the rescue
      # returned {:success, %{assertions: []}}, so the client saw
      # `reactive-proxy-test-result: success` for a spy that never ran.
      assert {:failure, results} = SpyInjection.evaluate(:not_a_map, [], 0, <<>>)

      assert [%{passed: false, reason: reason}] = results.assertions
      assert reason =~ "evaluation"
    end

    test "the crash reason surfaces in the failure-reason header" do
      {status, results} = SpyInjection.evaluate(:not_a_map, [], 0, <<>>)

      lines = SpyInjection.build_header_lines(%{test_id: "t-3"}, status, results, nil)

      assert {"reactive-proxy-test-result", "failure"} in lines
      assert Enum.any?(lines, fn {k, _} -> k == "reactive-proxy-test-failure-reason" end)
    end
  end
end
