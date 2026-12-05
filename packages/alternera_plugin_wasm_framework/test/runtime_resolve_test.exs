defmodule Alternera.PluginWasmFramework.RuntimeResolveTest do
  # Serial: it sets the framework's `:runtime` env and the
  # ALTERNERA_WASM_RUNTIME and ALTERNERA_WASM_HOST_PATH variables, which
  # every language call of the node reads.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.PluginWasmFramework.Runtime

  @app :alternera_plugin_wasm_framework
  @missing "/nonexistent/alternera_wasm_host"

  setup do
    runtime = Application.get_env(@app, :runtime)
    resolved = Application.get_env(@app, :resolved_runtime)

    variables =
      Map.new(~w(ALTERNERA_WASM_RUNTIME ALTERNERA_WASM_HOST_PATH), &{&1, System.get_env(&1)})

    Application.delete_env(@app, :runtime)
    Enum.each(variables, fn {name, _value} -> System.delete_env(name) end)

    on_exit(fn ->
      Application.put_env(@app, :runtime, runtime)
      Application.put_env(@app, :resolved_runtime, resolved)

      Enum.each(variables, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  test "the configuration's runtime is kept and logged" do
    Application.put_env(@app, :runtime, :wasmex)

    log = capture_log(fn -> assert Runtime.resolve() == Runtime.Wasmex end)

    assert log =~ "on wasmex (the configuration)"
    assert Application.get_env(@app, :runtime) == Runtime.Wasmex
  end

  test "ALTERNERA_WASM_RUNTIME picks one when the configuration names none" do
    System.put_env("ALTERNERA_WASM_RUNTIME", "wasmex")

    log = capture_log(fn -> assert Runtime.resolve() == Runtime.Wasmex end)

    assert log =~ "(ALTERNERA_WASM_RUNTIME)"
  end

  test "with nothing asked, a missing host program falls back to wasmex with a warning" do
    System.put_env("ALTERNERA_WASM_HOST_PATH", @missing)

    log = capture_log(fn -> assert Runtime.resolve() == Runtime.Wasmex end)

    assert log =~ "[warning]"
    assert log =~ "not on the default port runtime"
    assert log =~ @missing
    assert Runtime.impl() == Runtime.Wasmex
  end

  test "the port runtime asked for without its host program raises" do
    System.put_env("ALTERNERA_WASM_HOST_PATH", @missing)

    for asked <- [
          fn -> System.put_env("ALTERNERA_WASM_RUNTIME", "port") end,
          fn -> Application.put_env(@app, :runtime, :port) end
        ] do
      asked.()

      log =
        capture_log(fn ->
          assert_raise RuntimeError, ~r/port runtime was asked for .* #{@missing}/, fn ->
            Runtime.resolve()
          end
        end)

      assert log =~ "[error]"
      System.delete_env("ALTERNERA_WASM_RUNTIME")
    end
  end

  test "another value of ALTERNERA_WASM_RUNTIME raises" do
    System.put_env("ALTERNERA_WASM_RUNTIME", "native")

    capture_log(fn ->
      assert_raise ArgumentError, ~r/must be port or wasmex, got "native"/, fn ->
        Runtime.resolve()
      end
    end)
  end

  test "a host program that does not answer hello is not chosen by default" do
    # An executable that exits at once: it is there, but it does not serve.
    System.put_env("ALTERNERA_WASM_HOST_PATH", System.find_executable("true"))

    log = capture_log(fn -> assert Runtime.resolve() == Runtime.Wasmex end)

    assert log =~ "not on the default port runtime"
    assert log =~ "cannot serve"
  end

  test "the port runtime asked for with a host program that does not serve raises" do
    System.put_env("ALTERNERA_WASM_HOST_PATH", System.find_executable("true"))
    System.put_env("ALTERNERA_WASM_RUNTIME", "port")

    capture_log(fn ->
      assert_raise RuntimeError, ~r/asked for by ALTERNERA_WASM_RUNTIME, .*cannot serve/, fn ->
        Runtime.resolve()
      end
    end)
  end

  test "a :runtime that names no runtime module raises" do
    Application.put_env(@app, :runtime, :wasmtime)

    capture_log(fn ->
      assert_raise RuntimeError, ~r/names :wasmtime as the WebAssembly runtime/, fn ->
        Runtime.resolve()
      end
    end)
  end

  if not Alternera.PluginWasmFramework.Runtime.Port.Binary.available?(),
    do: @tag(skip: "the WebAssembly host program is not built (mix alternera.wasm_host)")

  test "a default choice is settled afresh, not taken for the configuration's" do
    System.put_env("ALTERNERA_WASM_HOST_PATH", @missing)
    capture_log(fn -> assert Runtime.resolve() == Runtime.Wasmex end)

    System.delete_env("ALTERNERA_WASM_HOST_PATH")

    log = capture_log(fn -> assert Runtime.resolve() == Runtime.Port end)
    assert log =~ "(the default)"
  end

  test "a runtime that was asked for stays the configuration's on the next call" do
    System.put_env("ALTERNERA_WASM_RUNTIME", "wasmex")
    capture_log(fn -> Runtime.resolve() end)
    System.delete_env("ALTERNERA_WASM_RUNTIME")

    log = capture_log(fn -> assert Runtime.resolve() == Runtime.Wasmex end)
    assert log =~ "(the configuration)"
  end

  test "impl/0 answers the port runtime when nothing is set" do
    assert Runtime.impl() == Runtime.Port
  end
end
