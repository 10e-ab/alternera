defmodule AlterneraProxy.Testing.CompiledTestsSurviveRestartTest do
  @moduledoc """
  After a restart, `TestsRuntime`'s `active_modules` map is empty — compiled
  modules live only in memory, and nothing repopulated it. The request path
  (`execute_mock_match/3`, `execute_spy_match/3`) read that map directly, so a
  tenant with a perfectly good active version silently fell back to
  INTERPRETED matching until someone clicked Activate again.

  These tests drive those two functions directly. An earlier version asserted
  on a `should_use_compiled?/2` predicate that looked authoritative but had no
  callers: it passed while the bug was still live. That function has since
  been deleted.

  The pipelines engine already self-heals this way (`Pipelines.Evaluator`
  lazily calls `Runtime.load_module/2`); tests now do too.

  A restart is simulated by clearing the runtime's in-memory state, which is
  exactly what a fresh boot looks like to these functions.
  """

  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Testing.TestExecutor
  alias AlterneraProxy.Testing.{TestsCompiler, TestsRuntime, TestsStorage}
  alias AlterneraProxyWeb.Tests.ExecutionsTab

  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant(%{name: "Restart #{System.unique_integer([:positive])}"})

    mock = %{
      "id" => Ecto.UUID.generate(),
      "name" => "restart mock",
      "type" => "mock",
      "enabled" => true,
      "priority" => 100,
      "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "/restart"}],
      "status_code" => 200,
      "response_text_body" => "ok"
    }

    # Compile AND store the bytecode, then activate — the state a tenant is in
    # when the server goes down.
    {:ok, result} = TestsCompiler.compile_tests(tenant.id, [mock], version: 1, test_type: :mock)

    :ok =
      TestsStorage.store_bytecode(
        tenant.id,
        1,
        result.module_name,
        result.bytecode,
        nil,
        result.metadata
      )

    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 1)

    {:ok, tenant: tenant, module_name: result.module_name}
  end

  # What a fresh boot looks like: the GenServer has no loaded/active modules.
  defp simulate_restart do
    :ok = TestsRuntime.reset_loaded_state()

    :ok
  end

  defp request do
    %{
      method: "GET",
      path: "/restart",
      host: "example.com",
      headers: %{},
      query_string: "",
      scheme: "https",
      port: 443
    }
  end

  test "matching still uses the compiled module after a restart", %{tenant: tenant} do
    assert {:ok, _data, %{match_type: :compiled}} =
             TestsRuntime.execute_mock_match(tenant.id, request())

    simulate_restart()

    # Previously {:fallback, :interpreted} — the module was gone from memory
    # and the request path never loaded it back.
    assert {:ok, _data, %{match_type: :compiled}} =
             TestsRuntime.execute_mock_match(tenant.id, request()),
           "compiled matching did not recover after restart — traffic would " <>
             "silently fall back to the interpreted matcher"
  end

  test "a tenant with no active version still falls back to interpreted", %{tenant: tenant} do
    {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, nil)
    simulate_restart()

    assert TestsRuntime.execute_mock_match(tenant.id, request()) == {:fallback, :interpreted}
  end

  describe "recorded version" do
    # Which compiled version served a match has to be recorded per execution:
    # the active version changes over time, so an old row must keep saying
    # what actually ran rather than pointing at whatever is active now.

    test "the match reports the compiled version that served it", %{tenant: tenant} do
      assert {:ok, _data, match_info} = TestsRuntime.execute_mock_match(tenant.id, request())

      assert match_info.match_type == :compiled
      assert match_info.version == 1
    end

    test "the version reaches the execution row and the UI reads it", %{tenant: tenant} do
      {:ok, _data, match_info} = TestsRuntime.execute_mock_match(tenant.id, request())

      recorded =
        match_info
        |> TestExecutor.match_context(42)
        |> TestExecutor.match_context_map()

      assert recorded.compiled_tests_version == 1

      # JSONB round-trips the keys to strings
      assert ExecutionsTab.execution_compiled_version(%{
               matched_conditions: %{"compiled_tests_version" => 1}
             }) == 1
    end

    test "an interpreted execution has no version", %{tenant: tenant} do
      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, nil)

      assert TestsRuntime.execute_mock_match(tenant.id, request()) == {:fallback, :interpreted}

      assert ExecutionsTab.execution_compiled_version(%{
               matched_conditions: %{"evaluation_mode" => "interpreted"}
             }) == nil
    end
  end

  describe "switching away from a loaded version" do
    # The in-memory map OUTLIVES a change: a module loaded earlier stayed in
    # active_modules, so switching to "None (interpreted)" or to a different
    # version kept serving the old module. The STORED active version has to
    # win, not whatever happens to be loaded.

    test "switching to interpreted stops using the compiled module", %{tenant: tenant} do
      # Warm the module into memory the way live traffic would
      assert {:ok, _data, %{match_type: :compiled}} =
               TestsRuntime.execute_mock_match(tenant.id, request())

      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, nil)

      assert TestsRuntime.execute_mock_match(tenant.id, request()) ==
               {:fallback, :interpreted},
             "still served by the compiled module after switching to interpreted"
    end

    test "switching versions serves the NEW version, not the loaded one", %{
      tenant: tenant,
      module_name: v1_module
    } do
      assert {:ok, _data, %{match_type: :compiled}} =
               TestsRuntime.execute_mock_match(tenant.id, request())

      # A second version whose mock answers a DIFFERENT path, so which module
      # is in play is observable from the match result.
      v2 = %{
        "id" => Ecto.UUID.generate(),
        "name" => "v2 mock",
        "type" => "mock",
        "enabled" => true,
        "priority" => 100,
        "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "/v2-only"}],
        "status_code" => 201,
        "response_text_body" => "v2"
      }

      {:ok, result} = TestsCompiler.compile_tests(tenant.id, [v2], version: 2, test_type: :mock)

      :ok =
        TestsStorage.store_bytecode(
          tenant.id,
          2,
          result.module_name,
          result.bytecode,
          nil,
          result.metadata
        )

      {:ok, _} = TestsStorage.set_active_version_by_type(tenant.id, :mock, 2)
      refute result.module_name == v1_module

      # v1's path must no longer match — v2 is active now
      assert TestsRuntime.execute_mock_match(tenant.id, request()) == {:error, :no_match}

      # and v2's path must
      v2_request = %{request() | path: "/v2-only"}

      assert {:ok, _data, %{match_type: :compiled}} =
               TestsRuntime.execute_mock_match(tenant.id, v2_request)
    end
  end

  test "the module is loaded from stored bytecode on demand", %{
    tenant: tenant,
    module_name: module_name
  } do
    simulate_restart()

    assert TestsRuntime.ensure_active_module(tenant.id, :mock, 1) == module_name
  end

  test "a missing version does not turn every request into a database read", %{tenant: tenant} do
    simulate_restart()

    # Version 99 was never compiled/stored
    assert TestsRuntime.ensure_active_module(tenant.id, :mock, 99) == nil

    # The failure is remembered, so the answer is still nil (and cheap)
    assert TestsRuntime.ensure_active_module(tenant.id, :mock, 99) == nil

    state = :sys.get_state(TestsRuntime)
    assert MapSet.member?(state.failed_loads, {tenant.id, :mock, 99})
  end

  test "a successful load clears an earlier failure for that tenant/type", %{tenant: tenant} do
    simulate_restart()

    assert TestsRuntime.ensure_active_module(tenant.id, :mock, 99) == nil
    assert MapSet.size(:sys.get_state(TestsRuntime).failed_loads) > 0

    # Loading the version that does exist must not leave the tenant poisoned
    assert TestsRuntime.ensure_active_module(tenant.id, :mock, 1) != nil

    state = :sys.get_state(TestsRuntime)

    refute Enum.any?(state.failed_loads, fn {t, type, _v} ->
             t == tenant.id and type == :mock
           end)
  end

  describe "the warm request path never calls the runtime process" do
    # `:sys.suspend/1` stops the runtime handling messages, so any
    # `GenServer.call/2` on the request path would block (and, after its
    # timeout, fall back to interpreted). An answer while suspended proves the
    # module was found without a message to the process — which is what keeps
    # every tenant's matching out of one mailbox.
    defp with_runtime_suspended(fun) do
      :ok = :sys.suspend(TestsRuntime)

      try do
        fun
        |> Task.async()
        |> Task.await(1_000)
      after
        :ok = :sys.resume(TestsRuntime)
      end
    end

    test "the active module is answered from ETS once loaded", %{
      tenant: tenant,
      module_name: module_name
    } do
      # Cold: the first request loads through the process.
      assert {:ok, _data, %{match_type: :compiled}} =
               TestsRuntime.execute_mock_match(tenant.id, request())

      assert {:ok, _data, %{match_type: :compiled}} =
               with_runtime_suspended(fn ->
                 TestsRuntime.execute_mock_match(tenant.id, request())
               end)

      assert with_runtime_suspended(fn ->
               TestsRuntime.ensure_active_module(tenant.id, :mock, 1)
             end) == module_name
    end

    test "a pinned version is answered from ETS once loaded", %{
      tenant: tenant,
      module_name: module_name
    } do
      assert TestsRuntime.get_module_for_version(tenant.id, :mock, 1) == module_name

      assert with_runtime_suspended(fn ->
               TestsRuntime.get_module_for_version(tenant.id, :mock, 1)
             end) == module_name
    end

    test "switching back to a version still in memory is warm again", %{
      tenant: tenant,
      module_name: v1_module
    } do
      v2 = %{
        "id" => Ecto.UUID.generate(),
        "name" => "v2 mock",
        "type" => "mock",
        "enabled" => true,
        "priority" => 100,
        "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "/v2-only"}],
        "status_code" => 201,
        "response_text_body" => "v2"
      }

      {:ok, result} = TestsCompiler.compile_tests(tenant.id, [v2], version: 2, test_type: :mock)

      :ok =
        TestsStorage.store_bytecode(
          tenant.id,
          2,
          result.module_name,
          result.bytecode,
          nil,
          result.metadata
        )

      assert TestsRuntime.ensure_active_module(tenant.id, :mock, 1) == v1_module
      assert TestsRuntime.ensure_active_module(tenant.id, :mock, 2) == result.module_name
      # Back to v1, which never left memory: one call marks it active again…
      assert TestsRuntime.ensure_active_module(tenant.id, :mock, 1) == v1_module

      # …and from then on it is answered without one.
      assert with_runtime_suspended(fn ->
               TestsRuntime.ensure_active_module(tenant.id, :mock, 1)
             end) == v1_module
    end

    test "after a restart the first request loads again, re-syncing enabled state", %{
      tenant: tenant,
      module_name: module_name
    } do
      assert TestsRuntime.ensure_active_module(tenant.id, :mock, 1) == module_name

      simulate_restart()

      # The mirror was emptied with the state, so the next request goes
      # through the process and its load re-runs the enabled-state sync.
      assert :ets.lookup(:tests_runtime_modules, {:active, tenant.id, :mock}) == []
      assert :ets.lookup(:tests_runtime_modules, {:loaded, tenant.id, :mock, 1}) == []

      assert TestsRuntime.ensure_active_module(tenant.id, :mock, 1) == module_name
    end

    test "an unloaded module is never handed out from ETS", %{
      tenant: tenant,
      module_name: module_name
    } do
      assert TestsRuntime.ensure_active_module(tenant.id, :mock, 1) == module_name
      :ok = TestsRuntime.unload_module(tenant.id, :mock)

      assert :ets.lookup(:tests_runtime_modules, {:active, tenant.id, :mock}) == []
      assert :ets.lookup(:tests_runtime_modules, {:loaded, tenant.id, :mock, 1}) == []
      refute :erlang.module_loaded(module_name)

      # and the next request loads it again through the process
      assert TestsRuntime.ensure_active_module(tenant.id, :mock, 1) == module_name
    end
  end
end
