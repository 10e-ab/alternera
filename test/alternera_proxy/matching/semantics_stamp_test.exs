defmodule AlterneraProxy.Matching.SemanticsStampTest do
  @moduledoc """
  The matching-semantics stamp (contracts/matching.md §5).

  Compiled pipelines and compiled tests are stored as bytecode and outlive
  the code that generated them: a module compiled before a matching rule
  changed kept serving its old answer, with nothing to tell it apart from a
  current one. Neither compiler recorded the semantics it was built under,
  so after 044 changed the rules (unknown types, `negate`, path slashes, host
  case) every tenant in compiled mode would have kept the old behaviour
  until someone happened to recompile.

  Each generated module now exports `semantics_version/0` and writes it into
  its stored metadata; both compilation-status resources carry it and a
  `needs_recompile?` calculation; and the two request-path resolvers refuse
  a module whose stamp is missing or different, falling back to interpreted
  matching and emitting `[:alternera_proxy, :matching, :stale_module]`.

  A stale module is made from the real generated source with only its
  `semantics_version/0` changed (or renamed away), so the refusal can only be
  caused by the stamp. The same construction with the CURRENT stamp is the
  positive control: it must still serve compiled.
  """

  # async: false — loads compiled modules into the shared TestsRuntime and the code server,
  # and writes node-wide :pipelines_cache entries (eval mode, stale-semantics flag).
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Matching
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Storage
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.{TestsCompiler, TestsRuntime, TestsStorage}

  @moduletag :capture_log

  @event [:alternera_proxy, :matching, :stale_module]

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    tenant = create_tenant(%{name: "Stamp #{System.unique_integer([:positive])}"})

    on_exit(fn ->
      :ets.delete(:pipelines_cache, {tenant.id, :eval_mode})
      :ets.delete(:pipelines_cache, {tenant.id, :eval_mode_refreshing})
      :ets.delete(:pipelines_cache, {tenant.id, :eval_mode_retry_after})
      :ets.delete(:pipelines_cache, {tenant.id, :stale_semantics_logged})
    end)

    {:ok, tenant: tenant, current: Matching.semantics_version()}
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp pipeline do
    %{
      "id" => Ecto.UUID.generate(),
      "name" => "stamp",
      "enabled" => true,
      "priority" => 10,
      "continue" => false,
      "host_pattern" => "example.com",
      "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/stamp"}],
      "on_receive" =>
        PipelineFactory.steps_from(%{
          request_transformations: [%{"type" => "headers", "add" => %{"X-Stamp" => "1"}}]
        })
        |> PipelineFactory.sections_from()
        |> Map.fetch!(:on_receive)
    }
  end

  defp mock do
    %{
      "id" => Ecto.UUID.generate(),
      "name" => "stamp mock",
      "type" => "mock",
      "enabled" => true,
      "priority" => 100,
      "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "/stamp"}],
      "status_code" => 200,
      "response_text_body" => "ok"
    }
  end

  defp request do
    %{
      method: "GET",
      path: "/stamp",
      host: "example.com",
      headers: %{"host" => "example.com"},
      query_string: "",
      scheme: "https",
      port: 443
    }
  end

  # Metadata comes back from JSONB with string keys; the compile result holds
  # the map the compiler built, which may use either.
  defp stamp_in(metadata),
    do: Map.get(metadata, "semantics_version") || Map.get(metadata, :semantics_version)

  defp purge(module) do
    :code.purge(module)
    :code.delete(module)
    :code.purge(module)
    :ok
  end

  # The generated source with `def semantics_version` given a different body,
  # or renamed away (`:absent`) so the module no longer exports it. Asserts
  # the definition was found exactly once: a generated module without it is
  # itself a failure of §5.
  defp restamp(source, stamp) do
    {ast, found} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk(0, fn
        {:def, meta, [{:semantics_version, name_meta, args}, _body]}, count
        when args in [nil, []] ->
          replacement =
            case stamp do
              :absent ->
                {:def, meta, [{:__no_semantics_version__, name_meta, args}, [do: nil]]}

              version when is_integer(version) ->
                {:def, meta, [{:semantics_version, name_meta, args}, [do: version]]}
            end

          {replacement, count + 1}

        node, count ->
          {node, count}
      end)

    assert found == 1, "generated module defines semantics_version/0 #{found} times"
    ast
  end

  # Compile `ast` under `module` and hand back the bytecode, leaving nothing
  # in the code server: the request path must load it from storage.
  defp bytecode_for(module, ast) do
    purge(module)
    [{^module, bytecode}] = Code.compile_quoted(ast)
    purge(module)
    bytecode
  end

  # A pipelines version whose stored bytecode carries `stamp`.
  defp store_pipelines_version(tenant_id, version, stamp) do
    {:ok, result} =
      Pipelines.Compiler.compile_pipelines(tenant_id, [pipeline()], version: version)

    bytecode = bytecode_for(result.module_name, restamp(result.source, stamp))
    metadata = restamp_metadata(result.metadata, stamp)

    :ok = Storage.store_bytecode(tenant_id, version, result.module_name, bytecode, nil, metadata)
    on_exit(fn -> purge(result.module_name) end)
    result.module_name
  end

  # A mock version whose stored bytecode carries `stamp`.
  defp store_mock_version(tenant_id, version, stamp) do
    {:ok, result} =
      TestsCompiler.compile_tests(tenant_id, [mock()], version: version, test_type: :mock)

    bytecode = bytecode_for(result.module_name, restamp(result.source, stamp))
    metadata = restamp_metadata(result.metadata, stamp)

    :ok =
      TestsStorage.store_bytecode(tenant_id, version, result.module_name, bytecode, nil, metadata)

    on_exit(fn -> purge(result.module_name) end)
    result.module_name
  end

  # Whichever key spelling the compiler used, the stored map carries one.
  defp restamp_metadata(metadata, stamp) do
    metadata
    |> Map.drop([:semantics_version, "semantics_version"])
    |> Map.put(:semantics_version, stamp_value(stamp))
  end

  defp stamp_value(:absent), do: nil
  defp stamp_value(version), do: version

  # What a fresh boot looks like to TestsRuntime (as in
  # compiled_tests_survive_restart_test.exs).
  defp simulate_tests_restart do
    :sys.replace_state(TestsRuntime, fn state ->
      %{state | loaded_modules: %{}, active_modules: %{}, failed_loads: MapSet.new()}
    end)

    :ok
  end

  defp attach_stale_events do
    parent = self()
    handler = "stale-module-#{inspect(parent)}"

    :telemetry.attach(
      handler,
      @event,
      fn _event, measurements, metadata, _ -> send(parent, {:stale, measurements, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end

  defp needs_recompile?(status, tenant_id) do
    status
    |> Ash.load!(:needs_recompile?, actor: SystemActor.new(), tenant: tenant_id)
    |> Map.fetch!(:needs_recompile?)
  end

  defp pipelines_status(tenant_id) do
    {:ok, status} = Storage.get_compilation_status(tenant_id)
    status
  end

  defp tests_status(tenant_id) do
    TestsStorage.invalidate_cache(tenant_id)
    {:ok, status} = TestsStorage.get_compilation_status(tenant_id)
    status
  end

  # ---------------------------------------------------------------------------
  # The stamp is written
  # ---------------------------------------------------------------------------

  describe "pipelines stamp" do
    # §5: the generated module exports semantics_version/0 and the stored
    # metadata carries "semantics_version".
    test "module, stored metadata and status carry the current version", %{
      tenant: tenant,
      current: current
    } do
      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(tenant.id, [pipeline()], version: 1)

      on_exit(fn -> purge(result.module_name) end)

      assert function_exported?(result.module_name, :semantics_version, 0)
      assert result.module_name.semantics_version() == current
      assert stamp_in(result.metadata) == current

      # The path CompilationSupervisor takes.
      :ok =
        Storage.store_bytecode(
          tenant.id,
          1,
          result.module_name,
          result.bytecode,
          result.source,
          result.metadata
        )

      {:ok, _} = Storage.record_successful_compilation(tenant.id, 1, 1)

      {:ok, stored} = Storage.get_module(tenant.id, 1)
      assert stored.metadata["semantics_version"] == current

      assert pipelines_status(tenant.id).semantics_version == current
    end
  end

  describe "tests stamp" do
    # §5: the generated mock and spy modules export semantics_version/0 and
    # the stored metadata carries "semantics_version".
    test "module, stored metadata and status carry the current version", %{
      tenant: tenant,
      current: current
    } do
      {:ok, result} =
        TestsCompiler.compile_and_store(tenant.id, [mock()], version: 1, test_type: :mock)

      on_exit(fn -> purge(result.module_name) end)

      assert function_exported?(result.module_name, :semantics_version, 0)
      assert result.module_name.semantics_version() == current
      assert stamp_in(result.metadata) == current

      {:ok, stored} = TestsStorage.get_module_by_type(tenant.id, 1, :mock)
      assert stored.metadata["semantics_version"] == current

      assert tests_status(tenant.id).semantics_version == current
    end

    test "spy modules carry it too", %{tenant: tenant, current: current} do
      spy = %{
        "id" => Ecto.UUID.generate(),
        "name" => "stamp spy",
        "type" => "spy",
        "enabled" => true,
        "priority" => 100,
        "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "/stamp"}],
        "assertions" => %{}
      }

      {:ok, result} = TestsCompiler.compile_tests(tenant.id, [spy], version: 1, test_type: :spy)
      on_exit(fn -> purge(result.module_name) end)

      assert result.module_name.semantics_version() == current
      assert stamp_in(result.metadata) == current
    end
  end

  # ---------------------------------------------------------------------------
  # needs_recompile?
  # ---------------------------------------------------------------------------

  describe "pipelines needs_recompile?" do
    # §5: active_version != nil and (semantics_version == nil or != current).
    test "follows the stored stamp of an active version", %{tenant: tenant, current: current} do
      store_pipelines_version(tenant.id, 1, current)
      {:ok, _} = Storage.record_successful_compilation(tenant.id, 1, 1)
      {:ok, _} = Storage.set_active_version(tenant.id, 1)

      refute needs_recompile?(pipelines_status(tenant.id), tenant.id)

      {:ok, _} = Storage.update_compilation_status(tenant.id, %{semantics_version: current - 1})
      assert needs_recompile?(pipelines_status(tenant.id), tenant.id)

      {:ok, _} = Storage.update_compilation_status(tenant.id, %{semantics_version: nil})
      assert needs_recompile?(pipelines_status(tenant.id), tenant.id)
    end

    # §5: without an active version there is nothing to recompile for.
    test "is false with no active version", %{tenant: tenant, current: current} do
      {:ok, _} = Storage.record_successful_compilation(tenant.id, 1, 1)
      {:ok, _} = Storage.update_compilation_status(tenant.id, %{semantics_version: current - 1})
      {:ok, _} = Storage.set_active_version(tenant.id, nil)

      refute needs_recompile?(pipelines_status(tenant.id), tenant.id)
    end
  end

  describe "tests needs_recompile?" do
    # §5: the same calculation on the tests' status resource.
    test "follows the stored stamp of an active version", %{tenant: tenant, current: current} do
      {:ok, _} =
        TestsCompiler.compile_and_store(tenant.id, [mock()], version: 1, test_type: :mock)

      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)

      refute needs_recompile?(tests_status(tenant.id), tenant.id)

      {:ok, status} =
        TestsStorage.update_compilation_status(tenant.id, %{semantics_version: current - 1})

      assert needs_recompile?(status, tenant.id)

      {:ok, status} = TestsStorage.update_compilation_status(tenant.id, %{semantics_version: nil})
      assert needs_recompile?(status, tenant.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Pipelines gate: Pipelines.Evaluator.resolve_compiled_mode/2
  # ---------------------------------------------------------------------------

  describe "pipelines stale module" do
    # Positive control: the restamped module with the CURRENT stamp is served.
    test "a module with the current stamp is used", %{tenant: tenant, current: current} do
      module = store_pipelines_version(tenant.id, 1, current)

      assert Pipelines.Evaluator.get_evaluation_mode(tenant.id, 1) == {:compiled, module, 1}
    end

    # §5 gate, pipelines: a different value is :stale_semantics ⇒ interpreted;
    # a version pin is gated the same way.
    test "an older stamp evaluates interpreted, pinned", %{tenant: tenant, current: current} do
      store_pipelines_version(tenant.id, 2, current - 1)

      assert Pipelines.Evaluator.get_evaluation_mode(tenant.id, 2) == :interpreted
    end

    # §5 gate, pipelines: a missing semantics_version/0 is the same reason.
    test "a module without the stamp evaluates interpreted, pinned", %{tenant: tenant} do
      store_pipelines_version(tenant.id, 3, :absent)

      assert Pipelines.Evaluator.get_evaluation_mode(tenant.id, 3) == :interpreted
    end

    # §5 gate, pipelines: the active version resolves to {:ok, :interpreted}
    # and is cached like the other unusable reasons; one event per tenant.
    test "an active stale version evaluates interpreted and fires one event", %{
      tenant: tenant,
      current: current
    } do
      attach_stale_events()
      tenant_id = tenant.id

      store_pipelines_version(tenant_id, 4, current - 1)
      {:ok, _} = Storage.record_successful_compilation(tenant_id, 4, 1)
      {:ok, _} = Storage.set_active_version(tenant_id, 4)

      for _ <- 1..3 do
        assert Pipelines.Evaluator.get_evaluation_mode(tenant_id) == :interpreted
      end

      assert_receive {:stale, %{stored: stored, current: ^current},
                      %{tenant_id: ^tenant_id, kind: :pipelines}},
                     1_000

      assert stored == current - 1
      refute_receive {:stale, _, %{tenant_id: ^tenant_id}}, 200

      # A request evaluated through the gate is interpreted, not compiled.
      {:ok, tracked, _applied} = Pipelines.Evaluator.evaluate(request(), tenant_id)
      assert tracked.pipeline_evaluation_mode == :interpreted
    end

    # §5: a module without the function reports no stored version.
    test "a missing stamp reports stored: nil", %{tenant: tenant, current: current} do
      attach_stale_events()
      tenant_id = tenant.id

      store_pipelines_version(tenant_id, 5, :absent)
      {:ok, _} = Storage.record_successful_compilation(tenant_id, 5, 1)
      {:ok, _} = Storage.set_active_version(tenant_id, 5)

      assert Pipelines.Evaluator.get_evaluation_mode(tenant_id) == :interpreted

      assert_receive {:stale, %{stored: nil, current: ^current},
                      %{tenant_id: ^tenant_id, kind: :pipelines}},
                     1_000
    end
  end

  # ---------------------------------------------------------------------------
  # Tests gate: TestsRuntime.do_load_module
  # ---------------------------------------------------------------------------

  describe "tests stale module" do
    # Positive control: the restamped module with the CURRENT stamp is served.
    test "a module with the current stamp is used", %{tenant: tenant, current: current} do
      store_mock_version(tenant.id, 1, current)
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)
      simulate_tests_restart()

      assert {:ok, _data, %{match_type: :compiled}} =
               TestsRuntime.execute_mock_match(tenant.id, request())
    end

    # §5 gate, tests: a stale module is a failed load, memoised, so the
    # request path falls back; one event per tenant.
    test "an older stamp falls back to interpreted and fires one event", %{
      tenant: tenant,
      current: current
    } do
      attach_stale_events()
      tenant_id = tenant.id

      store_mock_version(tenant_id, 2, current - 1)
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant_id, :mock, 2)
      simulate_tests_restart()

      assert TestsRuntime.execute_match(tenant_id, request()) == {:fallback, :interpreted}
      assert TestsRuntime.execute_mock_match(tenant_id, request()) == {:fallback, :interpreted}

      assert_receive {:stale, %{stored: stored, current: ^current},
                      %{tenant_id: ^tenant_id, kind: :mock}},
                     1_000

      assert stored == current - 1
      refute_receive {:stale, _, %{tenant_id: ^tenant_id}}, 200

      # Memoised like any failed load.
      assert MapSet.member?(:sys.get_state(TestsRuntime).failed_loads, {tenant_id, :mock, 2})
    end

    # §5 gate, tests: a missing semantics_version/0 is stale too.
    test "a module without the stamp falls back to interpreted", %{
      tenant: tenant,
      current: current
    } do
      attach_stale_events()
      tenant_id = tenant.id

      store_mock_version(tenant_id, 3, :absent)
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant_id, :mock, 3)
      simulate_tests_restart()

      assert TestsRuntime.execute_mock_match(tenant_id, request()) == {:fallback, :interpreted}

      assert_receive {:stale, %{stored: nil, current: ^current},
                      %{tenant_id: ^tenant_id, kind: :mock}},
                     1_000
    end

    # §5 gate, tests: version pins (mock_version) go through the same check.
    test "a pinned stale version falls back to interpreted", %{tenant: tenant, current: current} do
      store_mock_version(tenant.id, 4, current - 1)
      simulate_tests_restart()

      assert TestsRuntime.execute_mock_match(tenant.id, request(), 4) == {:fallback, :interpreted}
    end

    # §5: the memo is cleared on compile/activate, so a recompile serves at once.
    test "a recompiled version is served after a stale one", %{tenant: tenant, current: current} do
      store_mock_version(tenant.id, 5, current - 1)
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 5)
      simulate_tests_restart()

      assert TestsRuntime.execute_mock_match(tenant.id, request()) == {:fallback, :interpreted}

      {:ok, result} =
        TestsCompiler.compile_and_store(tenant.id, [mock()], version: 6, test_type: :mock)

      on_exit(fn -> purge(result.module_name) end)
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 6)

      assert {:ok, _data, %{match_type: :compiled, version: 6}} =
               TestsRuntime.execute_mock_match(tenant.id, request())
    end
  end

  # ---------------------------------------------------------------------------
  # The product rename (docs/RENAME_TO_ALTERNERA.md)
  # ---------------------------------------------------------------------------

  # rename:keep (the module prefix stored modules carried before the rename)
  @old_prefix "ReactiveProxy"
  # The matching semantics of the last release before the rename; the
  # rename bumped it, which is what flags every stored module for a recompile.
  @pre_rename_semantics 12

  # The generated source compiled under the name a module built before the
  # rename carried, stamped with the last version from before it: what every
  # stored row holds on the first boot after the rename.
  defp store_pre_rename_version(store, compile, tenant_id, version) do
    {:ok, result} = compile.(version)
    # Compiling loads the module under its current name; after the rename no
    # module of that name was ever loaded.
    purge(result.module_name)

    old_module = Module.concat([@old_prefix | tl(Module.split(result.module_name))])

    ast =
      result.source
      |> restamp(@pre_rename_semantics)
      |> Macro.prewalk(fn
        {:defmodule, meta, [_name | rest]} -> {:defmodule, meta, [old_module | rest]}
        node -> node
      end)

    bytecode = bytecode_for(old_module, ast)
    metadata = restamp_metadata(result.metadata, @pre_rename_semantics)

    :ok = store.(tenant_id, version, inspect(old_module), bytecode, nil, metadata)
    on_exit(fn -> purge(old_module) end)
    old_module
  end

  describe "a module stored before the rename" do
    test "pipelines evaluate interpreted and the status asks for a recompile", %{tenant: tenant} do
      store_pre_rename_version(
        &Storage.store_bytecode/6,
        &Pipelines.Compiler.compile_pipelines(tenant.id, [pipeline()], version: &1),
        tenant.id,
        7
      )

      {:ok, _} = Storage.record_successful_compilation(tenant.id, 7, 1)

      {:ok, _} =
        Storage.update_compilation_status(tenant.id, %{semantics_version: @pre_rename_semantics})

      {:ok, _} = Storage.set_active_version(tenant.id, 7)

      # The bytecode names the old module, so the load refuses it outright.
      assert Pipelines.Evaluator.get_evaluation_mode(tenant.id, 7) == :interpreted
      assert Pipelines.Evaluator.get_evaluation_mode(tenant.id) == :interpreted
      assert needs_recompile?(pipelines_status(tenant.id), tenant.id)

      # A recompile under the running code is served compiled again.
      {:ok, result} = Pipelines.Compiler.compile_pipelines(tenant.id, [pipeline()], version: 8)
      on_exit(fn -> purge(result.module_name) end)

      :ok =
        Storage.store_bytecode(
          tenant.id,
          8,
          result.module_name,
          result.bytecode,
          result.source,
          result.metadata
        )

      {:ok, _} = Storage.record_successful_compilation(tenant.id, 8, 1)
      {:ok, _} = Storage.set_active_version(tenant.id, 8)

      assert Pipelines.Evaluator.get_evaluation_mode(tenant.id, 8) ==
               {:compiled, result.module_name, 8}

      refute needs_recompile?(pipelines_status(tenant.id), tenant.id)
    end

    test "mocks fall back to interpreted and the status asks for a recompile", %{tenant: tenant} do
      store_pre_rename_version(
        &TestsStorage.store_bytecode/6,
        &TestsCompiler.compile_tests(tenant.id, [mock()], version: &1, test_type: :mock),
        tenant.id,
        7
      )

      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 7)

      {:ok, status} =
        TestsStorage.update_compilation_status(tenant.id, %{
          semantics_version: @pre_rename_semantics
        })

      simulate_tests_restart()

      assert TestsRuntime.execute_mock_match(tenant.id, request()) == {:fallback, :interpreted}
      assert needs_recompile?(status, tenant.id)
    end
  end
end
