defmodule AlterneraProxy.Testing.RegexConditionLimitTest do
  @moduledoc """
  A test's or a pipeline's regex is the tenant's and the value it is matched
  against is the client's. A match that runs past the limit is no match, and
  it is reported: under `Regex.match?/2` it was also no match, 120 ms later
  and without a word.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.RegexCache
  alias AlterneraProxy.Testing.Assertions.RequestHeaderAssertion
  alias AlterneraProxy.Testing.ConditionEvaluator

  @pattern "^x(a+)+$"
  @value "x" <> String.duplicate("a", 40) <> "!"

  setup do
    # Shared with regex_cache_limit_test, which is async too.
    raise_module_level(RegexCache, :warning)
  end

  test "a header condition" do
    condition = %{
      "type" => "header",
      "name" => "x-id",
      "operator" => "regex",
      "value" => @pattern
    }

    log =
      capture_log(fn ->
        assert ConditionEvaluator.evaluate_condition(condition, %{headers: %{"x-id" => @value}}) ==
                 :no_match
      end)

    assert log =~ "match_limit"
  end

  test "a header condition that finishes still matches" do
    condition = %{"type" => "header", "name" => "x-id", "operator" => "regex", "value" => "^xa+$"}

    assert {:match, _details} =
             ConditionEvaluator.evaluate_condition(condition, %{headers: %{"x-id" => "xaaa"}})
  end

  test "a pipeline's wildcard host pattern" do
    refute Matcher.host_pattern_matches?("*.example.com", "evil.test")
    assert Matcher.host_pattern_matches?("*.example.com", "api.example.com")
  end

  test "a request header assertion" do
    config = %{"header_name" => "x-id", "operator" => "matches", "value" => @pattern}

    log =
      capture_log(fn ->
        assert {:error, _reason} =
                 RequestHeaderAssertion.evaluate(config, %{headers: %{"x-id" => @value}}, %{})
      end)

    assert log =~ "match_limit"
  end
end
