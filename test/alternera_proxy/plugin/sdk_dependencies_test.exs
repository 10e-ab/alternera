defmodule AlterneraProxy.Plugin.SdkDependenciesTest do
  @moduledoc """
  The SDK in `packages/alternera_plugin_sdk` calls nothing of the application
  around it, which depends on the SDK and never the other way round: what the
  SDK needs comes through `Plugin.Host`. A beam's imports list its remote
  calls, whatever alias wrote them. The editor package,
  `packages/alternera_plugin_editor`, holds the same rule, and so do the
  plugin packages built on the two (Map, Throttle, Circuit breaker,
  Response cache, Validate JSON, Validate API definition, Set, Transform,
  Script) or on the SDK alone (Rewrite, Request); none of them depends on
  another. The one shared package besides the SDK and the editor is the
  plugin hosts' runtime, `packages/alternera_plugin_hosts`, which holds no
  plugin: Camel and Command are built on it, and it holds the same rule.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Proxy.Streaming.H1Grammar

  @application "Elixir.AlterneraProxy"
  @sdk "Elixir.AlterneraProxy.Plugin"
  # The UI kit is a contract package too: the proxy's look as components,
  # which the editor contract delegates to.
  @ui_kit "Elixir.AlterneraProxy.UIKit"

  defp modules(app) do
    {:ok, modules} = :application.get_key(app, :modules)
    modules
  end

  defp sdk_modules, do: modules(:alternera_plugin_sdk)

  defp forbidden?(called, own) do
    name = Atom.to_string(called)

    String.starts_with?(name, @application) and called not in own and
      name != @sdk and not String.starts_with?(name, @sdk <> ".") and
      name != @ui_kit and not String.starts_with?(name, @ui_kit <> ".")
  end

  defp forbidden_calls(module, own) do
    path = :code.which(module)
    {:ok, {^module, [imports: imports]}} = :beam_lib.chunks(path, [:imports])

    for {called, _function, _arity} <- imports, forbidden?(called, own), uniq: true, do: called
  end

  test "the SDK's header name rule is the proxy's token rule" do
    for byte <- 0..255 do
      # Between letters: the parser trims a name's ends.
      name = <<?a, byte, ?a>>
      location = %{"in" => "request_headers", "name" => name}

      assert match?({:ok, _location}, Location.parse(location)) == H1Grammar.token?(name)
      assert Location.header_name?(<<byte>>) == H1Grammar.token?(<<byte>>)
    end

    for name <- ["", " X", "X ", "X-Env"],
        do: assert(Location.header_name?(name) == H1Grammar.token?(name))
  end

  test "the SDK holds the shared step modules" do
    modules = sdk_modules()

    for module <- [
          AlterneraProxy.Plugin.Body,
          AlterneraProxy.Plugin.Error,
          AlterneraProxy.Plugin.Input,
          AlterneraProxy.Plugin.JsonArrayStream,
          AlterneraProxy.Plugin.Location,
          AlterneraProxy.Plugin.MediaType,
          AlterneraProxy.Plugin.Provisional.Analysis,
          AlterneraProxy.Plugin.Provisional.Calls,
          AlterneraProxy.Plugin.Provisional.Editing,
          AlterneraProxy.Plugin.Provisional.HeapPeak,
          AlterneraProxy.Plugin.Provisional.Reads,
          AlterneraProxy.Plugin.Provisional.Reductions,
          AlterneraProxy.Plugin.Provisional.StepHeap,
          AlterneraProxy.Plugin.Provisional.Store,
          AlterneraProxy.Plugin.StepOutputs,
          AlterneraProxy.Plugin.Targets,
          AlterneraProxy.Plugin.UnresolvedVariableError,
          AlterneraProxy.Plugin.ValueType,
          AlterneraProxy.Plugin.Variables
        ] do
      assert module in modules
    end
  end

  test "no SDK module calls the application" do
    assert Map.new(sdk_modules(), &{&1, forbidden_calls(&1, [])})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "no module of the editor package calls the application" do
    own = modules(:alternera_plugin_editor)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "no module of the UI kit calls the application" do
    own = modules(:alternera_ui_kit)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the runtime SDK does not depend on LiveView" do
    refute :phoenix_live_view in Application.spec(:alternera_plugin_sdk, :applications)
  end

  test "the Map plugin calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_map)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Set package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_set)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Rewrite package calls only itself and the SDK" do
    own = modules(:alternera_plugin_rewrite)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Script package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_script)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Request package calls only itself and the SDK" do
    own = modules(:alternera_plugin_request)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the plugin hosts' runtime calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_hosts)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Camel and Command packages call only themselves, the runtime, the SDK and the editor" do
    runtime = modules(:alternera_plugin_hosts)

    for app <- [:alternera_plugin_camel, :alternera_plugin_command] do
      own = modules(app)

      assert Map.new(own, &{&1, forbidden_calls(&1, own ++ runtime)})
             |> Map.filter(fn {_module, calls} -> calls != [] end) == %{},
             "#{app} calls outside itself, the runtime and the SDK"
    end
  end

  test "the Transform package calls only itself and the SDK" do
    own = modules(:alternera_plugin_transform)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Throttle package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_throttle)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Circuit breaker package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_circuit_breaker)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Response cache package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_response_cache)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Validate JSON package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_validate)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Validate API definition package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_validate_api)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Anypoint MQ package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_anypoint_mq)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end

  test "the Amazon SQS package calls only itself, the SDK and the editor contract" do
    own = modules(:alternera_plugin_sqs)

    assert Map.new(own, &{&1, forbidden_calls(&1, own)})
           |> Map.filter(fn {_module, calls} -> calls != [] end) == %{}
  end
end
