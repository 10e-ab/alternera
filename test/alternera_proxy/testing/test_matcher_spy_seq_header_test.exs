defmodule AlterneraProxy.Testing.TestMatcherSpySeqHeaderTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.TestMatcher

  describe "check_test_header/1 - ALTERNERA-PROXY-TEST-SPY-SEQ parsing" do
    test "the header reaches the create opts verbatim" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock,spy",
        "ALTERNERA-PROXY-TEST-SPY-SEQ" => "null, 1, 22.1"
      }

      assert {:auto_create, "session-1", opts} = TestMatcher.check_test_header(headers)
      assert opts.spy_seq == "null, 1, 22.1"
    end

    test "the key is absent when the header is not sent" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock,spy",
        "ALTERNERA-PROXY-TEST-SPY-URL" => "/api/"
      }

      assert {:auto_create, "session-1", opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts, :spy_seq)
      assert opts.spy_url == "/api/"
    end

    test "the header is a control action, not a label" do
      headers = %{
        "ALTERNERA-PROXY-TEST-ID" => "session-1",
        "ALTERNERA-PROXY-TEST-CREATE" => "mock,spy",
        "ALTERNERA-PROXY-TEST-SPY-SEQ" => "null"
      }

      assert "ALTERNERA-PROXY-TEST-SPY-SEQ" in TestMatcher.control_headers()
      assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts.labels, "test-spy-seq")
    end
  end

  describe "check_test_header/1 - ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH" do
    defp create_headers(extra) do
      Map.merge(
        %{
          "ALTERNERA-PROXY-TEST-ID" => "session-1",
          "ALTERNERA-PROXY-TEST-CREATE" => "mock,spy"
        },
        extra
      )
    end

    test "the value is carried RAW to the create opts" do
      # This function runs per request (twice on the H1 leg), so it does no
      # parsing and emits no log line; `AutoMockCreator` validates the value
      # once, on the CREATE it governs.
      for sent <- ["0", "1", " 3 ", "not-a-number"] do
        headers = create_headers(%{"ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH" => sent})

        assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
        assert opts.create_max_depth == sent
      end
    end

    test "the key is absent when the header is not sent" do
      assert {:auto_create, _id, opts} = TestMatcher.check_test_header(create_headers(%{}))
      refute Map.has_key?(opts, :create_max_depth)
    end

    test "a malformed value still yields an :auto_create for the creator to judge" do
      headers = create_headers(%{"ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH" => "two"})

      assert {:auto_create, "session-1", _opts} = TestMatcher.check_test_header(headers)
    end

    test "the header is a control action, not a label" do
      assert "ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH" in TestMatcher.control_headers()

      headers = create_headers(%{"ALTERNERA-PROXY-TEST-CREATE-MAX-DEPTH" => "1"})
      assert {:auto_create, _id, opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts.labels, "test-create-max-depth")
    end
  end
end
