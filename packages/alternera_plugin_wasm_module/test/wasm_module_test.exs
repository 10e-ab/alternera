defmodule AlterneraProxy.Plugins.WasmModuleTest do
  @moduledoc """
  The WebAssembly module step end to end with no proxy around: the upload
  and its checks, the example JSON transformer run on a body, the
  configuration checked on save, the named parameters bound and enforced,
  and a run refused for a tenant that did not store the module. Files
  live in the test process (`Plugin.Test.Host`).
  """
  use ExUnit.Case, async: true
  use AlterneraProxy.Plugin.Test.Contract

  alias AlterneraProxy.Plugin.Provisional.Files
  alias AlterneraProxy.Plugin.Signature
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.WasmModule
  alias AlterneraProxy.PluginWasmFramework.Modules
  alias AlterneraProxy.PluginWasmFramework.Upload
  alias AlterneraProxy.PluginWasmFramework.UploadedModules

  @tenant "wasm-module-test"
  @json_fields Path.expand("../priv/examples/json_fields.wasm", __DIR__)
  @params Path.expand("fixtures/params.wasm", __DIR__)
  @json_digest @json_fields |> File.read!() |> Modules.digest()
  @params_digest @params |> File.read!() |> Modules.digest()
  @mapping ~s({"customerId": "id", "customerName": "name"})
  @bindings %{
    "stores" => %{"sessions" => "checkout-sessions"},
    "pipelines" => %{"enrich" => "enrich-order"},
    "variables" => %{"region" => "REGION"},
    "secrets" => %{"api_key" => "API_KEY"}
  }

  setup do
    for path <- [@json_fields, @params] do
      {:ok, _stored} = Files.put(@tenant, "wasm_module", File.read!(path), %{}, uploaded_by: "u1")
    end

    :ok
  end

  plugin_contract(WasmModule,
    settings: [
      %{
        "direction" => "request",
        "module" => %{"digest" => "sha256:#{@json_digest}", "name" => "json_fields.wasm"},
        "source" => ~s({"customerId": "id", "customerName": "name"})
      },
      %{
        "direction" => "response",
        "module" => %{"digest" => "sha256:#{@params_digest}", "name" => "params.wasm"},
        "bindings" => %{
          "stores" => %{"sessions" => "checkout-sessions"},
          "pipelines" => %{"enrich" => "enrich-order"},
          "variables" => %{"region" => "REGION"},
          "secrets" => %{"api_key" => "API_KEY"}
        },
        "source" => ~s({"do": "log"}),
        "target" => %{"in" => "vars", "name" => "got"}
      }
    ]
  )

  test "the committed modules are the builds their checksums name" do
    for path <- [@json_fields, @params] do
      [sum | _] = path |> Kernel.<>(".sha256") |> File.read!() |> String.split()
      assert Modules.digest(File.read!(path)) == sum
    end
  end

  describe "the upload" do
    test "takes a module, compiles it and answers what it declares" do
      assert {:ok, accepted} =
               Upload.accept(
                 WasmModule.language(),
                 "upload-tenant",
                 "u1",
                 "params.wasm",
                 File.read!(@params)
               )

      assert accepted.digest == @params_digest
      assert accepted.new?
      assert accepted.uses.stores == %{"sessions" => ["get", "put"]}
      assert accepted.uses.pipelines == ["enrich"]

      assert {:ok, %{size: size, uploaded_by: "u1"}} =
               Files.info("upload-tenant", "wasm_module", @params_digest)

      assert size == File.stat!(@params).size
    end

    test "keeps the first upload of the same file" do
      bytes = File.read!(@json_fields)

      assert {:ok, %{new?: true}} =
               Upload.accept(WasmModule.language(), "again", "u1", "a.wasm", bytes)

      assert {:ok, %{new?: false}} =
               Upload.accept(WasmModule.language(), "again", "u2", "b.wasm", bytes)

      assert {:ok, %{uploaded_by: "u1"}} = Files.info("again", "wasm_module", @json_digest)
    end

    test "a file the tenant already stored is not compiled again" do
      bytes = File.read!(@json_fields)

      assert {:ok, %{new?: true}} =
               Upload.accept(WasmModule.language(), "stored", "u1", "a.wasm", bytes)

      UploadedModules.clear()

      ref = make_ref()
      me = self()
      id = "stored-compile-#{inspect(ref)}"

      :telemetry.attach(
        id,
        [:alternera_proxy, :wasm_module, :compile],
        fn _event, _m, meta, _c ->
          if meta[:tenant_id] == "stored", do: send(me, {ref, meta.reason})
        end,
        nil
      )

      try do
        assert {:ok, %{new?: false}} =
                 Upload.accept(WasmModule.language(), "stored", "u2", "b.wasm", bytes)

        refute_received {^ref, _reason}
      after
        :telemetry.detach(id)
      end
    end

    test "a file past the tenant's quota is refused before it compiles" do
      {:ok, _big} =
        Files.put("full", "wasm_module", :crypto.strong_rand_bytes(256 * 1_048_576 - 10), %{},
          uploaded_by: "u1"
        )

      ref = make_ref()
      me = self()
      id = "quota-compile-#{inspect(ref)}"

      :telemetry.attach(
        id,
        [:alternera_proxy, :wasm_module, :compile],
        fn _event, _m, meta, _c -> if meta[:tenant_id] == "full", do: send(me, {ref, meta}) end,
        nil
      )

      try do
        assert {:error, message} =
                 Upload.accept(
                   WasmModule.language(),
                   "full",
                   "u1",
                   "a.wasm",
                   File.read!(@json_fields)
                 )

        assert message =~ "does not fit"
        refute_received {^ref, _meta}
      after
        :telemetry.detach(id)
      end
    end

    test "refuses an upload with no user signed in" do
      assert {:error, message} =
               Upload.accept(
                 WasmModule.language(),
                 "no-user",
                 nil,
                 "a.wasm",
                 File.read!(@json_fields)
               )

      assert message =~ "sign in again"
      assert :not_found = Files.info("no-user", "wasm_module", @json_digest)
    end

    test "refuses a start function, an unknown import, two memories and missing exports" do
      cases = [
        {"(func $s) (start $s)", "start function"},
        {~s|(import "env" "evil" (func))|, "imports env.evil"},
        {"(memory 1)", "more than one memory"}
      ]

      for {extra, words} <- cases do
        assert {:error, message} = Upload.check(module(extra))
        assert message =~ words, "#{extra}: #{message}"
      end

      assert {:error, message} =
               Upload.check(module("", ~s|(memory (export "memory") 1 1 shared)|))

      assert message =~ "shared"

      assert {:error, message} = Upload.check(wat("(memory (export \"memory\") 1)"))

      assert message =~
               "does not export alternera_abi, alternera_alloc, alternera_run, alternera_check"

      assert {:error, message} = Upload.check("not a module")
      assert message == "The file is not a WebAssembly module."
    end

    test "refuses a memory that starts above the node's ceiling" do
      assert {:error, message} =
               Upload.check(module("", "(memory (export \"memory\") 4000)"))

      assert message =~ "more than this node's ceiling"
    end

    test "refuses a malformed alternera.uses section" do
      section = ~s|(@custom "alternera.uses" "{\\"stores\\": {\\"s\\": [\\"drop\\"]}}")|

      assert {:error, message} =
               Upload.accept(WasmModule.language(), "bad-uses", "u1", "x.wasm", module(section))

      assert message =~ "unknown operation"
    end
  end

  describe "the JSON field example" do
    test "rebuilds each record field for field" do
      body = ~s([{"id": 1, "name": "Ada", "extra": true}, {"id": 2, "name": "Grace"}])
      result = run(json_settings(@mapping), body)

      assert {:ok, _body, _summary, %{writes: [{%{in: :request_body}, new_body}]}} = result

      assert Jason.decode!(new_body) == [
               %{"customerId" => 1, "customerName" => "Ada"},
               %{"customerId" => 2, "customerName" => "Grace"}
             ]
    end

    test "a configuration that is not a mapping is refused on save with its line" do
      assert {:error, [message]} = WasmModule.init(json_settings("{\n  \"a\": 1\n}"))
      assert message =~ "WebAssembly module configuration is refused: line 2"
    end

    test "an empty configuration is refused by the module" do
      assert {:error, [message]} = WasmModule.init(json_settings(""))
      assert message =~ "configuration maps output fields to input fields"
    end
  end

  describe "named parameters" do
    test "a save refuses a declared parameter left unbound, naming it" do
      settings = params_settings(%{"do" => "log"}) |> Map.delete("bindings")
      assert {:error, messages} = WasmModule.init(settings)
      assert "WebAssembly module: Store parameter sessions is not bound to a store" in messages
      assert Enum.any?(messages, &(&1 =~ "Secret parameter api_key"))
    end

    test "a binding the module does not declare is refused" do
      settings =
        params_settings(%{"do" => "log"})
        |> put_in(["bindings", "stores", "other"], "x")

      assert {:error, [message]} = WasmModule.init(settings)
      assert message =~ "Store parameter other is bound but the module does not declare it"
    end

    test "a store call reaches the bound store" do
      assert got(run(params_settings(%{"do" => "store"}), "x")) == %{
               "ok" => true,
               "value" => %{"n" => 1}
             }

      assert {:ok, %{value: %{"n" => 1}}} =
               AlterneraProxy.Plugin.Test.Host.store_get(@tenant, "checkout-sessions", "k")
    end

    test "an undeclared parameter and an undeclared operation are refused" do
      assert %{"error" => %{"type" => "not_declared"}} =
               got(run(params_settings(%{"do" => "undeclared_name"}), "x"))

      assert %{"error" => %{"type" => "not_declared", "message" => message}} =
               got(run(params_settings(%{"do" => "undeclared_op"}), "x"))

      assert message =~ "delete operation on store parameter sessions"
    end

    test "a variable and a secret are read through their bindings" do
      context = %{tenant_vars: %{"REGION" => "north"}}
      assert %{"value" => "north"} = got(run(params_settings(%{"do" => "var"}), "x", context))

      assert %{"value" => "{{secret.API_KEY}}"} =
               got(run(params_settings(%{"do" => "secret"}), "x"))
    end

    test "a pipeline call goes to the bound pipeline" do
      call = fn target, state, _time_left ->
        send(self(), {:called, target})
        {{:ok, %{view: %{}, current: nil, result: "done"}}, state}
      end

      result =
        run(params_settings(%{"do" => "pipeline"}), "x", %{
          call_pipeline: %{run: call, state: nil}
        })

      assert_received {:called, {"enrich-order", %{"x" => 1}}}
      assert %{"value" => "done"} = got(result)
    end

    test "an allocation loop ends as memory_limit" do
      assert {:error, :memory_limit, _message} = run(params_settings(%{"do" => "alloc"}), "x")
    end

    test "the bound pipelines are the ones called, the bound names the templates" do
      settings = params_settings(%{"do" => "log"})
      assert WasmModule.pipelines_called(settings) == ["enrich-order"]
      refute WasmModule.tenant_vars_unseen?(settings)

      derived = WasmModule.signature(settings, %Signature{})
      texts = Enum.map(derived.templates, & &1.text)
      assert "{{REGION}}" in texts
      assert "{{secret.API_KEY}}" in texts
      assert derived.tenant_vars and derived.secret_references
    end

    test "the bound stores are read and written, and a store rename reaches them" do
      settings = params_settings(%{"do" => "log"})
      assert WasmModule.stores(settings) == {["checkout-sessions"], ["checkout-sessions"]}

      assert {:ok, renamed} =
               WasmModule.rename(settings, :store, "checkout-sessions", "sessions-v2")

      assert renamed["bindings"]["stores"] == %{"sessions" => "sessions-v2"}
      assert renamed["bindings"]["pipelines"] == settings["bindings"]["pipelines"]

      assert {:ok, ^settings} = WasmModule.rename(settings, :store, "other", "x")
      assert WasmModule.rename(settings, :var, "a", "b") == :unknown
    end
  end

  test "a run for a tenant that did not store the module is refused" do
    result = run(json_settings(@mapping), "[]", %{tenant_id: "another-tenant"})
    assert {:error, :module_not_found, message} = result
    assert message =~ "sha256:#{@json_digest}"
  end

  test "describe and pinned_files show the module, never its bytes" do
    settings = json_settings(@mapping)

    assert WasmModule.describe(settings) ==
             "Request: WebAssembly module, json_fields.wasm, sha256:#{String.slice(@json_digest, 0, 8)}…"

    assert [%{digest: @json_digest}] = WasmModule.pinned_files(settings)
  end

  ## Helpers

  defp json_settings(source) do
    %{
      "direction" => "request",
      "module" => %{"digest" => "sha256:#{@json_digest}", "name" => "json_fields.wasm"},
      "source" => source
    }
  end

  defp params_settings(config) do
    %{
      "direction" => "request",
      "module" => %{"digest" => "sha256:#{@params_digest}", "name" => "params.wasm"},
      "bindings" => @bindings,
      "source" => Jason.encode!(config),
      "target" => %{"in" => "vars", "name" => "got"}
    }
  end

  defp run(settings, body, context \\ %{}) do
    context =
      PluginTest.context(
        Map.merge(
          %{phase: :request_body, side: :request, tenant_id: @tenant, tenant_vars: %{}},
          context
        )
      )

    step = PluginTest.step!(WasmModule, settings)
    PluginTest.run_step(step, :request_body, body, context)
  end

  defp got(result) do
    case result do
      {:ok, _body, _summary, %{writes: writes}} ->
        Enum.find_value(writes, fn {%{in: :vars, name: "got"}, value} -> plain(value) end)

      other ->
        flunk("expected a write, got #{inspect(other)}")
    end
  end

  defp plain(%Jason.OrderedObject{values: values}),
    do: Map.new(values, fn {k, v} -> {k, plain(v)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  # A module with the interface's exports, `extra` added, and a memory
  # unless `memory` says otherwise.
  defp module(extra, memory \\ ~s|(memory (export "memory") 1)|) do
    wat("""
    #{extra}
    #{memory}
    (func (export "alternera_abi") (result i32) i32.const 0)
    (func (export "alternera_alloc") (param i32) (result i32) i32.const 1024)
    (func (export "alternera_run") (param i32 i32) (result i64) i64.const 0)
    (func (export "alternera_check") (param i32 i32) (result i64) i64.const 0)
    """)
  end

  defp wat(body) do
    {:ok, wasm} = Wasmex.Wat.to_wasm("(module #{body})")
    wasm
  end
end
