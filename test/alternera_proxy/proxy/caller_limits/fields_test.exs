defmodule AlterneraProxy.Proxy.CallerLimits.FieldsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.CallerLimits.Fields

  test "both limits, in one field each" do
    plan = %{
      rate: %{requests: 10, per_seconds: 1, burst: 20},
      quota: %{requests: 1000, period: :day}
    }

    assert [
             {"ratelimit-policy", ~s("rate";q=20;w=1, "quota";q=1000;w=86400)},
             {"ratelimit", ~s("rate";r=19;t=1, "quota";r=999;t=42)}
           ] =
             Fields.build(plan, %{remaining: 19, reset_ms: 100}, %{
               remaining: 999,
               reset_ms: 41_001
             })
  end

  test "a limit with no state is left out; Retry-After rounds up" do
    plan = %{rate: %{requests: 1, per_seconds: 60, burst: 1}, quota: %{requests: 5, period: :day}}

    assert [{"ratelimit-policy", ~s("quota";q=5;w=86400)}, {"ratelimit", ~s("quota";r=0;t=1)}] =
             Fields.build(plan, nil, %{remaining: 0, reset_ms: 1})

    assert Fields.build(%{rate: nil, quota: nil}, nil, nil) == []
    assert Fields.retry_after(1) == {"retry-after", "1"}
    assert Fields.retry_after(1_001) == {"retry-after", "2"}
  end
end
