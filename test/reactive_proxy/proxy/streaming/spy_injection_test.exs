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
end
