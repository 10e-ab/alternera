defmodule ReactiveProxy.Testing.TestMatcherDelayHeaderTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.TestMatcher

  describe "check_test_header/1 - REACTIVE-PROXY-TEST-DELAY parsing" do
    test "parses 'real' as :real delay" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "real"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == :real
    end

    test "parses 'auto' as :real delay" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "auto"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == :real
    end

    test "parses case-insensitively (REAL, Auto)" do
      for value <- ["REAL", "Auto", "REAL", "aUtO"] do
        headers = %{
          "REACTIVE-PROXY-TEST-ID" => "test-1",
          "REACTIVE-PROXY-TEST-CREATE" => "mock",
          "REACTIVE-PROXY-TEST-DELAY" => value
        }

        assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
        assert opts[:delay] == :real, "expected :real for value #{inspect(value)}"
      end
    end

    test "parses integer string as explicit delay" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "500"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == 500
    end

    test "parses '0' as explicit 0 delay" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "0"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == 0
    end

    test "rejects negative integers" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "-100"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts, :delay)
    end

    test "rejects garbage values" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "not-a-number"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts, :delay)
    end

    test "omits delay key when header is absent" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      refute Map.has_key?(opts, :delay)
    end

    test "trims whitespace around value" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "  real  "
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      assert opts[:delay] == :real
    end

    test "passes delay in auto_update opts" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-UPDATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "real"
      }

      assert {:auto_update, "test-1", update_info} = TestMatcher.check_test_header(headers)
      assert update_info[:delay] == :real
    end

    test "passes integer delay in auto_update opts" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-UPDATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "250"
      }

      assert {:auto_update, "test-1", update_info} = TestMatcher.check_test_header(headers)
      assert update_info[:delay] == 250
    end

    test "delay header is not treated as a label" do
      headers = %{
        "REACTIVE-PROXY-TEST-ID" => "test-1",
        "REACTIVE-PROXY-TEST-CREATE" => "mock",
        "REACTIVE-PROXY-TEST-DELAY" => "real"
      }

      assert {:auto_create, "test-1", opts} = TestMatcher.check_test_header(headers)
      labels = opts[:labels] || %{}
      refute Map.has_key?(labels, "delay")
      refute Map.has_key?(labels, "test-delay")
    end
  end
end
