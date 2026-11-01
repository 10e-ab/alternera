defmodule AlterneraProxy.Testing.TestMatcherDelayHeaderTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.TestMatcher

  describe "check_test_header/1 - ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY parsing" do
    test "defaults to auto when the header is absent" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock"
      }

      assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
      assert opts.assert_request_body == :auto
      assert opts.assert_request_body_skip == []
    end

    test "each mode is honoured" do
      base = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock"
      }

      for {value, expected} <- [
            {"off", :off},
            {"none", :off},
            {"presence", :presence},
            {"auto", :auto},
            {"equals", :auto},
            {"  EQUALS  ", :auto}
          ] do
        headers = Map.put(base, "ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY", value)
        assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
        assert opts.assert_request_body == expected, "for #{inspect(value)}"
      end
    end

    test "an unknown value falls back to the default rather than dropping the assertion" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY" => "sometimes"
      }

      assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
      assert opts.assert_request_body == :auto
    end

    test "the skip list takes the same type vocabulary as CREATE" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock,spy",
        "ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY-SKIP" => "spy"
      }

      assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
      assert opts.assert_request_body_skip == [:spy]
    end

    test "UPDATE carries the same options" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-UPDATE" => "true",
        "ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY" => "equals"
      }

      assert {:auto_update, _id, opts} = TestMatcher.check_test_header(headers)
      assert opts.assert_request_body == :auto
    end

    test "the assert headers never become labels" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY" => "off",
        "ALTERNERA-PROXY-TEST-ASSERT-REQUEST-BODY-SKIP" => "mock"
      }

      assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts.labels, "assert-request-body")
      refute Map.has_key?(opts.labels, "assert-request-body-skip")
    end
  end

  describe "check_test_header/1 - ALTERNERA-PROXY-TEST-DELAY parsing" do
    test "parses 'real' as :real delay" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "real"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == :real
    end

    test "parses 'auto' as :real delay" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "auto"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == :real
    end

    test "parses case-insensitively (REAL, Auto)" do
      for value <- ["REAL", "Auto", "REAL", "aUtO"] do
        headers = %{
          "ALTERNERA-PROXY-TEST-ID" => "test-1",
          "ALTERNERA-PROXY-TEST-CREATE" => "mock",
          "ALTERNERA-PROXY-TEST-DELAY" => value
        }

        assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
        assert opts[:delay] == :real, "expected :real for value #{inspect(value)}"
      end
    end

    test "parses integer string as explicit delay" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "500"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == 500
    end

    test "parses '0' as explicit 0 delay" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "0"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == 0
    end

    test "rejects negative integers" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "-100"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts, :delay)
    end

    test "rejects garbage values" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "not-a-number"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts, :delay)
    end

    test "omits delay key when header is absent" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts, :delay)
    end

    test "trims whitespace around value" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "  real  "
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == :real
    end

    test "passes delay in auto_update opts" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-UPDATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "real"
      }

      assert {:auto_update, "test-1", update_info} = TestMatcher.check_test_header(headers)
      assert update_info[:delay] == :real
    end

    test "passes integer delay in auto_update opts" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-UPDATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "250"
      }

      assert {:auto_update, "test-1", update_info} = TestMatcher.check_test_header(headers)
      assert update_info[:delay] == 250
    end

    test "delay header is not treated as a label" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "ALTERNERA-PROXY-TEST-DELAY" => "real"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      labels = opts[:labels] || %{}
      refute Map.has_key?(labels, "delay")
      refute Map.has_key?(labels, "test-delay")
    end

    test "the call depth header is the proxy's own, never a label" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "test-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock",
        "alternera-proxy-depth" => "3",
        "ALTERNERA-PROXY-ENV" => "staging"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:labels] == %{"env" => "staging"}
    end
  end

  describe "control_headers/1" do
    test "keeps only alternera-proxy-* keys, in any case, uppercased" do
      headers = [
        {"host", "example.com"},
        {"referer", "https://example.com/"},
        {"Alternera-Proxy-Test-Id", "t-1"},
        {"alternera-proxy-env", "staging"},
        {"my-alternera-proxy-test-id", "not-a-control"},
        {"Alternera-Proxy-Depth", "3"},
        {"r", "short"}
      ]

      assert TestMatcher.control_headers(headers) == %{
               "ALTERNERA-PROXY-TEST-ID" => "t-1",
               "ALTERNERA-PROXY-ENV" => "staging"
             }
    end

    test "a header list answers like its map, labels included" do
      headers = [
        {"accept", "*/*"},
        {"Alternera-Proxy-Test-Id", "t-1"},
        {"ALTERNERA-PROXY-TEST-CREATE", "mock"},
        {"alternera-proxy-env", "staging"}
      ]

      assert TestMatcher.auto_mock_mutation?(headers)

      assert {:auto_create, "t-1", %{labels: %{"env" => "staging"}}} =
               TestMatcher.check_test_header(Map.new(headers))

      refute TestMatcher.auto_mock_mutation?([{"accept", "*/*"}, {"referer", "x"}])
      assert TestMatcher.check_test_header(%{"accept" => "*/*"}) == :no_header
    end
  end
end
