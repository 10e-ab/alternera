defmodule AlterneraProxy.Proxy.Streaming.SpyInjectionTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.SpyInjection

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
        Enum.find(lines, fn {k, _} -> k == "alternera-proxy-test-failure-reason" end)

      refute reason =~ "\r", "CR must be stripped from the failure reason"
      refute reason =~ "\n", "LF must be stripped from the failure reason"
      # Content is preserved (just flattened to a single header line).
      assert reason =~ "X-Injected: evil"
    end

    test "leaves clean values intact" do
      lines =
        SpyInjection.build_header_lines(%{test_id: "t-2"}, :success, %{assertions: []}, "7")

      assert {"alternera-proxy-test-result", "success"} in lines
      assert {"alternera-proxy-test-seq", "7"} in lines
      assert {"alternera-proxy-test-executed", "true"} in lines
    end
  end

  describe "fold_entry_into_report/2 — the entry spy joins the policy's aggregated report" do
    @report ~s({"summary": {"count": 1,"matched": 1,"success": 1,"failure": 0,"excluded": 0},"calls": {"1": "mock:success"},"subtrees": {}})

    test "a failing entry spy is added as call 0 and the summary counts it" do
      headers = [{"content-type", "application/json"}, {"Alternera-Proxy-Test-Report", @report}]

      assert [{"content-type", _}, {"Alternera-Proxy-Test-Report", json}] =
               SpyInjection.fold_entry_into_report(headers, :failure)

      assert %{
               "summary" => %{
                 "count" => 2,
                 "matched" => 2,
                 "success" => 1,
                 "failure" => 1,
                 "excluded" => 0
               },
               "calls" => %{"0" => "spy:failure", "1" => "mock:success"},
               "subtrees" => %{}
             } = Jason.decode!(json)
    end

    test "a passing entry spy bumps success" do
      [{_, json}] =
        SpyInjection.fold_entry_into_report([{"alternera-proxy-test-report", @report}], :success)

      assert %{
               "summary" => %{"count" => 2, "success" => 2, "failure" => 0},
               "calls" => %{"0" => "spy:success"}
             } = Jason.decode!(json)
    end

    test "a response without a report is left untouched" do
      headers = [{"content-type", "application/json"}]
      assert SpyInjection.fold_entry_into_report(headers, :failure) == headers
    end

    test "an unparseable report is left untouched" do
      headers = [{"alternera-proxy-test-report", "not json"}]
      assert SpyInjection.fold_entry_into_report(headers, :failure) == headers
    end

    test "only the first of duplicated report headers is folded" do
      headers = [
        {"alternera-proxy-test-report", @report},
        {"Alternera-Proxy-Test-Report", @report}
      ]

      assert [{_, first}, {_, second}] = SpyInjection.fold_entry_into_report(headers, :failure)
      assert %{"calls" => %{"0" => "spy:failure"}} = Jason.decode!(first)
      assert second == @report
    end

    test "a JSON-array report is passed through and logged by shape, not by value" do
      big = Jason.encode!(Enum.map(1..2000, &"call-#{&1}"))
      headers = [{"alternera-proxy-test-report", big}]

      # Module-scoped: this file is async, and raising the GLOBAL primary level
      # unmutes every test running beside it for the duration.
      Logger.put_module_level(AlterneraProxy.Proxy.Streaming.SpyInjection, :warning)
      on_exit(fn -> Logger.delete_module_level(AlterneraProxy.Proxy.Streaming.SpyInjection) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert SpyInjection.fold_entry_into_report(headers, :failure) == headers
        end)

      assert log =~ "not a JSON object (JSON array"
      refute log =~ "call-1999"
    end

    test "a report whose calls is not an object is passed through, logged by shape" do
      # Module-scoped: this file is async, and raising the GLOBAL primary level
      # unmutes every test running beside it for the duration.
      Logger.put_module_level(AlterneraProxy.Proxy.Streaming.SpyInjection, :warning)
      on_exit(fn -> Logger.delete_module_level(AlterneraProxy.Proxy.Streaming.SpyInjection) end)

      headers = [{"alternera-proxy-test-report", ~s({"summary":{"count":1},"calls":[]})}]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert SpyInjection.fold_entry_into_report(headers, :failure) == headers
        end)

      assert log =~ ~s(its "calls" is not an object)
    end

    test "finalize_response_headers/5 folds the report and appends the spy lines" do
      headers = [{"content-type", "application/json"}, {"alternera-proxy-test-report", @report}]

      out = SpyInjection.finalize_response_headers(headers, %{test_id: "t1"}, :failure, %{}, "3")

      assert [{"content-type", _}, {"alternera-proxy-test-report", json} | spy_lines] = out
      assert %{"calls" => %{"0" => "spy:failure"}} = Jason.decode!(json)
      assert {"alternera-proxy-test-result", "failure"} in spy_lines
      assert {"alternera-proxy-test-seq", "3"} in spy_lines
      assert {"alternera-proxy-test-id", "t1"} in spy_lines
    end

    test "the raw twin matches a padded header name like the tuple path does" do
      raw = "HTTP/1.1 200 OK\r\nAlternera-Proxy-Test-Report : #{@report}\r\n\r\n"

      assert "HTTP/1.1 200 OK\r\nAlternera-Proxy-Test-Report : " <> tail =
               SpyInjection.fold_entry_into_raw(raw, :failure)

      assert %{"calls" => %{"0" => "spy:failure"}} =
               tail |> String.trim_trailing("\r\n\r\n") |> Jason.decode!()
    end

    test "the raw H1 head twin rewrites the line in place" do
      raw =
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nAlternera-Proxy-Test-Report: #{@report}\r\nDate: x\r\n\r\n"

      rewritten = SpyInjection.fold_entry_into_raw(raw, :failure)

      assert [
               "HTTP/1.1 200 OK",
               "Content-Type: application/json",
               "Alternera-Proxy-Test-Report: " <> json,
               "Date: x"
             ] =
               rewritten |> String.trim_trailing("\r\n\r\n") |> String.split("\r\n")

      assert %{"calls" => %{"0" => "spy:failure"}, "summary" => %{"failure" => 1}} =
               Jason.decode!(json)

      assert String.ends_with?(rewritten, "\r\n\r\n")
    end

    test "the raw twin leaves a head without a report untouched" do
      raw = "HTTP/1.1 200 OK\r\nDate: x\r\n\r\n"
      assert SpyInjection.fold_entry_into_raw(raw, :failure) == raw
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
      # `alternera-proxy-test-result: success` for a spy that never ran.
      assert {:failure, results} = SpyInjection.evaluate(:not_a_map, [], 0, <<>>)

      assert [%{passed: false, reason: reason}] = results.assertions
      assert reason =~ "evaluation"
    end

    test "the crash reason surfaces in the failure-reason header" do
      {status, results} = SpyInjection.evaluate(:not_a_map, [], 0, <<>>)

      lines = SpyInjection.build_header_lines(%{test_id: "t-3"}, status, results, nil)

      assert {"alternera-proxy-test-result", "failure"} in lines
      assert Enum.any?(lines, fn {k, _} -> k == "alternera-proxy-test-failure-reason" end)
    end
  end
end
