defmodule ReactiveProxy.Plugins.ConfigurationTest do
  @moduledoc """
  The Configuration plugin is today's per-rule overrides behind the plugin
  contract: the same values, ranges and legacy vocabulary, read once, handed
  to the forwarder as directives, never touching the message.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Plugins.Configuration

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "configuration",
    step: 0,
    phase: :request
  }

  test "is gated on its licence feature" do
    assert Configuration.__plugin__().feature == Configuration.Overrides.feature()
  end

  describe "init/1" do
    test "reads today's values" do
      assert {:ok, opts} =
               Configuration.init(%{
                 "retry_policy" => "safe",
                 "timeout_ms" => 30_000,
                 "protocol_preference" => "http1"
               })

      assert opts == %{retry_policy: :safe, timeout_ms: 30_000, protocol_preference: :http1}
    end

    test "maps the legacy vocabulary as Overrides.parse/1 does" do
      for settings <- [
            %{"retry_policy" => "safe_methods"},
            %{"retry_policy" => "none"},
            %{"protocol_preference" => "http2_only"},
            %{"protocol_preference" => "http2_preferred"},
            %{"protocol_preference" => "http1_only"}
          ] do
        {parsed, []} = Configuration.Overrides.parse(settings)
        assert {:ok, ^parsed} = Configuration.init(settings)
      end
    end

    test "refuses a value it cannot read, naming it" do
      assert {:error, [message]} = Configuration.init(%{"timeout_ms" => 50})
      assert message =~ "timeout_ms=50"
    end

    test "refuses an unknown setting" do
      assert {:error, [message]} = Configuration.init(%{"owner" => "team-a"})
      assert message =~ "owner"
    end

    test "no settings is no overrides" do
      assert {:ok, %{}} = Configuration.init(%{})
    end
  end

  test "request/3 leaves the request alone and returns the overrides as directives" do
    request = %{method: "GET", host: "example.com", headers: %{"A" => "b"}}
    {:ok, opts} = Configuration.init(%{"timeout_ms" => 30_000})

    assert {:cont, ^request, %{directives: %{timeout_ms: 30_000}, summary: summary}} =
             Configuration.request(request, opts, @context)

    assert summary.overrides == %{timeout_ms: 30_000}
  end

  test "runs in the request phase only, needing no body" do
    {:ok, opts} = Configuration.init(%{"timeout_ms" => 30_000})
    assert Configuration.requirements(opts) == [:request]
  end

  test "describe/1 lists the overrides" do
    text = Configuration.describe(%{"timeout_ms" => 30_000, "retry_policy" => "safe"})
    assert text =~ "30000"
    assert text =~ "safe"
    assert Configuration.describe(%{}) =~ "No overrides"
  end
end
