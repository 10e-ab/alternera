defmodule ReactiveProxy.RoutingRules.OverridesTest do
  @moduledoc """
  The one parser behind routing-rule configuration overrides: today's
  vocabulary, the 2025-10 vocabulary it must still read, what it refuses,
  the per-key first-match merge, and the licence gate in `effective/1`.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Proxy.Streaming.RetryPolicy
  alias ReactiveProxy.RoutingRules.Overrides

  defp with_feature(enabled?, fun) do
    Licensing.put_test_override(:features, %{rule_overrides: enabled?})

    try do
      fun.()
    after
      Licensing.delete_test_override(:features)
    end
  end

  describe "parse/1" do
    test "reads today's vocabulary under string keys" do
      assert {%{retry_policy: :idempotent, timeout_ms: 5_000, protocol_preference: :http2}, []} =
               Overrides.parse(%{
                 "retry_policy" => "idempotent",
                 "timeout_ms" => 5_000,
                 "protocol_preference" => "http2"
               })
    end

    test "reads atom keys and atom values (an MCP or API caller)" do
      assert {%{retry_policy: :disabled, timeout_ms: 2_000, protocol_preference: :http1}, []} =
               Overrides.parse(%{
                 retry_policy: :disabled,
                 timeout_ms: "2000",
                 protocol_preference: :http1
               })
    end

    test "maps the 2025-10 vocabulary onto today's values" do
      assert {%{retry_policy: :safe}, []} = Overrides.parse(%{"retry_policy" => "safe_methods"})
      assert {%{retry_policy: :disabled}, []} = Overrides.parse(%{"retry_policy" => "none"})

      for old <- ~w(http2_only http2_preferred prefer_http2) do
        assert {%{protocol_preference: :http2}, []} =
                 Overrides.parse(%{"protocol_preference" => old}),
               old
      end

      assert {%{protocol_preference: :http1}, []} =
               Overrides.parse(%{"protocol_preference" => "http1_only"})
    end

    test "empty and tenant-default spellings are no override" do
      assert {%{}, []} =
               Overrides.parse(%{
                 "retry_policy" => "",
                 "timeout_ms" => "",
                 "protocol_preference" => "auto"
               })

      assert {%{}, []} = Overrides.parse(%{"timeout_ms" => nil})
      assert {%{}, []} = Overrides.parse(nil)
      assert {%{}, []} = Overrides.parse(%{"unrelated" => "kept elsewhere"})

      # The three keys accept the same spellings.
      for spelling <- ["auto", "default", "tenant_default", " Default "] do
        assert {%{}, []} = Overrides.parse(%{"timeout_ms" => spelling}), spelling
      end
    end

    test "today's retry policies are RetryPolicy's own list" do
      for policy <- RetryPolicy.policies() do
        assert {%{retry_policy: ^policy}, []} =
                 Overrides.parse(%{"retry_policy" => Atom.to_string(policy)})
      end
    end

    test "reports what it cannot read instead of guessing" do
      assert {%{timeout_ms: 1_000}, invalid} =
               Overrides.parse(%{
                 "retry_policy" => "sometimes",
                 "timeout_ms" => 1_000,
                 "protocol_preference" => "http3"
               })

      assert invalid == [{"retry_policy", "sometimes"}, {"protocol_preference", "http3"}]
    end

    test "timeout must be an integer inside the tenant bounds" do
      {min, max} = Overrides.timeout_bounds()
      assert {%{timeout_ms: ^min}, []} = Overrides.parse(%{"timeout_ms" => min})

      assert {%{timeout_ms: ^max}, []} =
               Overrides.parse(%{"timeout_ms" => Integer.to_string(max)})

      assert {%{}, [{"timeout_ms", 999}]} = Overrides.parse(%{"timeout_ms" => 999})
      assert {%{}, [{"timeout_ms", "1e4"}]} = Overrides.parse(%{"timeout_ms" => "1e4"})
      assert {%{}, [{"timeout_ms", 600_001}]} = Overrides.parse(%{"timeout_ms" => 600_001})
    end
  end

  describe "normalize_metadata/1" do
    test "rewrites the stored form to today's vocabulary and keeps other keys" do
      assert {:ok,
              %{
                "retry_policy" => "safe",
                "timeout_ms" => 3_000,
                "protocol_preference" => "http2",
                "owner" => "team-a"
              }} =
               Overrides.normalize_metadata(%{
                 "retry_policy" => "safe_methods",
                 "timeout_ms" => "3000",
                 "protocol_preference" => "http2_preferred",
                 "owner" => "team-a"
               })
    end

    test "drops no-override spellings rather than storing them" do
      assert {:ok, %{"owner" => "x"}} =
               Overrides.normalize_metadata(%{"owner" => "x", "retry_policy" => ""})
    end

    test "refuses an unreadable value" do
      assert {:error, [{"protocol_preference", "spdy"}]} =
               Overrides.normalize_metadata(%{"protocol_preference" => "spdy"})
    end
  end

  describe "strip/1 and strip_invalid/1" do
    test "strip removes every override key under either spelling" do
      assert %{"owner" => "x"} =
               Overrides.strip(%{"owner" => "x", "timeout_ms" => 1_000, retry_policy: "safe"})
    end

    test "strip_invalid removes only the unreadable ones" do
      assert %{"timeout_ms" => 1_000} =
               Overrides.strip_invalid(%{"timeout_ms" => 1_000, "retry_policy" => "maybe"})
    end
  end

  describe "of_rule/1" do
    test "prefers a pre-parsed :overrides map" do
      assert %{timeout_ms: 1_500} =
               Overrides.of_rule(%{
                 overrides: %{timeout_ms: 1_500},
                 metadata: %{"timeout_ms" => 9}
               })
    end

    test "falls back to parsing metadata" do
      assert %{protocol_preference: :http1} =
               Overrides.of_rule(%{metadata: %{"protocol_preference" => "http1"}})

      assert %{} == Overrides.of_rule(%{})
    end
  end

  describe "merge/1" do
    test "per key, the first rule that sets it wins" do
      assert %{timeout_ms: 1_000, retry_policy: :disabled, protocol_preference: :http2} ==
               Overrides.merge([
                 %{timeout_ms: 1_000},
                 %{timeout_ms: 2_000, retry_policy: :disabled},
                 %{protocol_preference: :http2, retry_policy: :all_methods}
               ])
    end

    test "identity for a single rule and empty for none" do
      assert %{timeout_ms: 1_000} == Overrides.merge([%{timeout_ms: 1_000}])
      assert %{} == Overrides.merge([])
    end
  end

  describe "effective/1" do
    test "applies the merged set when the feature is enabled" do
      with_feature(true, fn ->
        assert %{timeout_ms: 1_000, protocol_preference: :http1} ==
                 Overrides.effective([
                   %{metadata: %{"timeout_ms" => 1_000}},
                   %{overrides: %{protocol_preference: :http1, timeout_ms: 5_000}}
                 ])
      end)
    end

    test "is empty when the feature is not enabled, whatever the rules carry" do
      with_feature(false, fn ->
        assert %{} == Overrides.effective([%{metadata: %{"timeout_ms" => 1_000}}])
      end)
    end

    test "never consults the licence for rules without overrides" do
      with_feature(false, fn ->
        assert %{} == Overrides.effective([%{metadata: %{"owner" => "x"}}, %{}])
      end)
    end
  end

  describe "contributions/1" do
    test "credits a key to the first rule that sets it, never to a later one repeating it" do
      first = %{overrides: %{retry_policy: :safe, timeout_ms: 1_000}}
      second = %{overrides: %{retry_policy: :safe, protocol_preference: :http2}}
      third = %{overrides: %{timeout_ms: 2_000}}

      assert [
               {%{retry_policy: :safe, timeout_ms: 1_000},
                %{retry_policy: :safe, timeout_ms: 1_000}},
               {%{retry_policy: :safe, protocol_preference: :http2},
                %{protocol_preference: :http2}},
               {%{timeout_ms: 2_000}, %{}}
             ] == Overrides.contributions([first, second, third])
    end

    test "a rule without overrides contributes none and the contributions merge to the effective set" do
      rules = [%{overrides: %{}}, %{metadata: %{"timeout_ms" => 1_000}}]

      assert [{%{}, %{}}, {%{timeout_ms: 1_000}, %{timeout_ms: 1_000}}] ==
               Overrides.contributions(rules)

      contributed = rules |> Overrides.contributions() |> Enum.map(&elem(&1, 1))

      assert Overrides.merge(contributed) ==
               Overrides.merge(Enum.map(rules, &Overrides.of_rule/1))
    end
  end

  describe "RetryPolicy.permits?/2" do
    test "the four policies name growing method sets" do
      refute RetryPolicy.permits?(:disabled, "GET")

      assert RetryPolicy.permits?(:safe, "GET")
      assert RetryPolicy.permits?(:safe, "OPTIONS")
      refute RetryPolicy.permits?(:safe, "PUT")

      assert RetryPolicy.permits?(:idempotent, "PUT")
      assert RetryPolicy.permits?(:idempotent, "DELETE")
      refute RetryPolicy.permits?(:idempotent, "POST")

      assert RetryPolicy.permits?(:all_methods, "POST")
      assert RetryPolicy.permits?(:all_methods, "PATCH")
    end
  end
end
