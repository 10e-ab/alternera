defmodule ReactiveProxy.Testing.TestMatcherSpySeqHeaderTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.TestMatcher

  describe "check_test_header/1 - REACTIVE-PROXY-TEST-SPY-SEQ parsing" do
    test "the header reaches the create opts verbatim" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "session-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock,spy",
        "REACTIVE-PROXY-TEST-SPY-SEQ" => "null, 1, 22.1"
      }

      assert {:auto_create, "session-1", opts} = TestMatcher.check_test_header(headers)
      assert opts.spy_seq == "null, 1, 22.1"
    end

    test "the key is absent when the header is not sent" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "session-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock,spy",
        "REACTIVE-PROXY-TEST-SPY-URL" => "/api/"
      }

      assert {:auto_create, "session-1", opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts, :spy_seq)
      assert opts.spy_url == "/api/"
    end

    test "the header is a control action, not a label" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "session-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock,spy",
        "REACTIVE-PROXY-TEST-SPY-SEQ" => "null"
      }

      assert "REACTIVE-PROXY-TEST-SPY-SEQ" in TestMatcher.control_headers()
      assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts.labels, "test-spy-seq")
    end
  end
end
