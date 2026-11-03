defmodule AlterneraProxyWeb.PipelinesLive.GuardTextTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.GuardText

  describe "summary/2" do
    test "a throttle's rate and concurrency, after its name" do
      assert GuardText.summary(:throttle, %{"calls" => 25, "per_ms" => 5000}) == "25 per 5 s"

      assert GuardText.summary(:throttle, %{
               "name" => "partner",
               "calls" => 2,
               "per_ms" => 1500,
               "max_concurrent" => 5
             }) == "partner · 2 per 1.5 s · 5 at a time"

      assert GuardText.summary(:throttle, %{"max_concurrent" => "3"}) == "3 at a time"
      assert GuardText.summary(:throttle, %{}) == nil
      # A rate needs both halves; text that is no number is left out.
      assert GuardText.summary(:throttle, %{"calls" => 25}) == nil
      assert GuardText.summary(:throttle, %{"max_concurrent" => "lots"}) == nil
    end

    test "a breaker's trip rule, its defaults filled in" do
      assert GuardText.summary(:circuit_breaker, %{}) == "opens after 5 failures for 30 s"

      assert GuardText.summary(:circuit_breaker, %{
               "name" => " pay ",
               "failures" => 1,
               "open_ms" => 120_000
             }) == "pay · opens after 1 failure for 2 min"
    end
  end

  test "duration/1 reads a millisecond count" do
    assert GuardText.duration(250) == "250 ms"
    assert GuardText.duration(5000) == "5 s"
    assert GuardText.duration(1500) == "1.5 s"
    assert GuardText.duration(60_000) == "1 min"
  end

  test "the defaults a blank field takes come from Guards" do
    assert GuardText.placeholder(:throttle, "max_wait_ms") == "10000"
    assert GuardText.placeholder(:throttle, "calls") == "none"
    assert GuardText.placeholder(:circuit_breaker, "name") == "its own"
    assert GuardText.range("open_ms") == {"100", "3600000"}
    assert GuardText.failures_counted(nil) == ~w(5xx connection timeout)
  end
end
