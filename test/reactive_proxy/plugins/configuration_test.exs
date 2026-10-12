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

  describe "settings_schema/0" do
    # The generated reference documents it; this holds it to what init/1 takes.
    test "lists exactly the keys, values, aliases and range init/1 takes" do
      schema = Configuration.settings_schema()
      assert Enum.map(schema, & &1.key) == Configuration.Overrides.keys()
      assert Enum.all?(schema, &(&1.required == false))

      for %{type: :enum, key: key, values: values, aliases: aliases} <- schema do
        assert values != []

        for value <- values do
          atom = String.to_existing_atom(key)
          assert {:ok, %{} = opts} = Configuration.init(%{key => value}), "#{key} #{value}"
          assert Configuration.Overrides.stored(atom, Map.fetch!(opts, atom)) == value
        end

        for {alias, value} <- aliases do
          atom = String.to_existing_atom(key)
          assert value in values
          assert {:ok, opts} = Configuration.init(%{key => alias}), "#{key} #{alias}"
          assert Configuration.Overrides.stored(atom, Map.fetch!(opts, atom)) == value
        end

        assert {:error, _} = Configuration.init(%{key => "bogus"}), key
      end

      for key <- Configuration.Overrides.keys(),
          spelling <- Configuration.Overrides.no_override() do
        assert {:ok, %{}} == Configuration.init(%{key => spelling}), "#{key} #{inspect(spelling)}"
      end

      %{type: :integer, range: {min, max}} = Enum.find(schema, &(&1.key == "timeout_ms"))
      assert {min, max} == {1_000, 600_000}

      for ms <- [min, max],
          do: assert({:ok, %{timeout_ms: ^ms}} = Configuration.init(%{"timeout_ms" => ms}))

      for ms <- [min - 1, max + 1],
          do: assert({:error, _} = Configuration.init(%{"timeout_ms" => ms}))

      %{type: :integer, range: {min, max}} =
        Enum.find(schema, &(&1.key == "spool_threshold_bytes"))

      assert {min, max} == {65_536, 1_073_741_824}

      for bytes <- [min, max] do
        assert {:ok, %{spool_threshold_bytes: ^bytes}} =
                 Configuration.init(%{"spool_threshold_bytes" => bytes})
      end

      for bytes <- [min - 1, max + 1],
          do: assert({:error, _} = Configuration.init(%{"spool_threshold_bytes" => bytes}))
    end
  end
end
