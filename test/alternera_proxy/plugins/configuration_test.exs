defmodule AlterneraProxy.Plugins.ConfigurationTest do
  @moduledoc """
  The Configuration plugin is today's per-rule overrides behind the plugin
  contract: the same values, ranges and legacy vocabulary, read once, handed
  to the forwarder as directives, never touching the message.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Configuration

  describe "licensing" do
    # The plugin is in every edition; its proxy keys are licensed apart.
    test "the plugin has no feature; each proxy key has Configuration's, plugins none" do
      assert Configuration.__plugin__().feature == nil

      for field <- Configuration.settings_schema() do
        if field.key == "plugins",
          do: refute(Map.has_key?(field, :feature)),
          else: assert(field.feature == Configuration.Overrides.feature(), field.key)
      end
    end

    test "call/3 passes on every override with the feature" do
      Licensing.put_test_override(:features, %{configuration_plugin: true})

      {:ok, opts} =
        Configuration.init(%{"timeout_ms" => 2000, "plugins" => %{"fail" => %{"status" => 418}}})

      assert {:ok, [], %{overrides: ^opts}, %{directives: ^opts}} =
               Configuration.call(%{}, opts, %{})
    end

    test "call/3 passes on only plugin settings without the feature, naming what it left" do
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      {:ok, opts} =
        Configuration.init(%{
          "timeout_ms" => 2000,
          "retry_policy" => "safe",
          "plugins" => %{"fail" => %{"status" => 418}}
        })

      kept = %{plugin_settings: %{"fail" => %{"status" => 418}}}

      assert {:ok, [], %{overrides: ^kept, unlicensed: [:retry_policy, :timeout_ms]},
              %{directives: ^kept}} = Configuration.call(%{}, opts, %{})

      {:ok, opts} = Configuration.init(%{"timeout_ms" => 2000})

      assert {:ok, [], %{overrides: %{}, unlicensed: [:timeout_ms]}, %{directives: %{}}} =
               Configuration.call(%{}, opts, %{})
    end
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

    test "reads the recording and redaction keys" do
      assert {:ok, opts} =
               Configuration.init(%{
                 "record_exchange" => false,
                 "record_execution" => "on",
                 "response_decompression" => "false",
                 "send_server_timing" => "on",
                 "redact_headers" => ["X-Api-Key"],
                 "redact_request_body" => ["secret=\\w+"]
               })

      assert opts == %{
               record_exchange: false,
               record_execution: true,
               response_decompression: false,
               send_server_timing: true,
               redact_headers: ["X-Api-Key"],
               redact_request_body: ["secret=\\w+"]
             }
    end

    test "refuses an unreadable boolean and a pattern that does not compile, naming them" do
      assert {:error, [message]} = Configuration.init(%{"record_exchange" => "maybe"})
      assert message =~ ~s(record_exchange="maybe")

      assert {:error, [message]} = Configuration.init(%{"redact_response_body" => ["(x"]})
      assert message =~ "redact_response_body"
      assert message =~ "(x"
    end

    test "no settings is no overrides" do
      assert {:ok, %{}} = Configuration.init(%{})
    end
  end

  test "call/3 writes nothing and returns the overrides as directives" do
    request = %{method: "GET", host: "example.com", headers: %{"A" => "b"}}
    step = PluginTest.step!(Configuration, %{"timeout_ms" => 30_000})

    assert {:cont, _request, %{directives: %{timeout_ms: 30_000}, summary: summary, writes: []}} =
             PluginTest.run_step(step, :request, request)

    assert summary.overrides == %{timeout_ms: 30_000}
  end

  test "touches nothing, so it runs in the request head, needing no body" do
    settings = %{"timeout_ms" => 30_000}
    {:ok, opts} = Configuration.init(settings)

    assert CallAdapter.requirements(
             Configuration,
             opts,
             CallAdapter.extras(Configuration, settings)
           ) ==
             [:request]
  end

  describe "load/1" do
    test "skips an unreadable new key and keeps the readable ones" do
      assert {:ok, %{record_exchange: false}, [skipped]} =
               Configuration.load(%{"record_exchange" => false, "redact_request_body" => ["(x"]})

      assert skipped =~ "redact_request_body"
    end
  end

  test "describe/1 names list overrides by their count" do
    text =
      Configuration.describe(%{
        "record_exchange" => false,
        "redact_headers" => ["x-api-key"],
        "redact_request_body" => ["a", "b"]
      })

    assert text == "record_exchange false, redact_headers 1 name, redact_request_body 2 patterns"

    assert Configuration.describe(%{"redact_query_params" => ["a", "b"]}) ==
             "redact_query_params 2 names"

    assert Configuration.describe(%{"redact_response_body" => ["a"]}) ==
             "redact_response_body 1 pattern"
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
      assert Enum.map(schema, & &1.key) == Configuration.Overrides.keys() ++ ["plugins"]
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

      for %{type: :list, key: key} = field <- schema do
        assert field.item == :string, key
        assert field.description =~ "tenant", key
      end

      assert schema |> Enum.filter(&(&1.type == :list)) |> Enum.map(& &1.key) ==
               ~w(redact_headers redact_query_params redact_request_body redact_response_body)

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
