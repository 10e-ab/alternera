defmodule ReactiveProxy.Testing.RuntimeEnabledStateSurvivesRestartTest do
  @moduledoc """
  Runtime toggling lets a test be disabled without recompiling: the DB row is
  updated and `:tests_enabled_state` gets an ETS entry, which the compiled
  module consults through `test_enabled?/3`.

  That table is created empty on every boot, and `test_enabled?/3` falls back to
  the flag baked in at COMPILE time when it finds no entry. The only code that
  repopulated it from the database was reachable exclusively through
  `load_active_modules_for_tenant/1`, which nothing called. So after a restart a
  test disabled through the UI came back ENABLED and resumed serving traffic —
  silently, since the DB still said disabled and the UI still showed disabled.

  The overlay is now rebuilt whenever a module is loaded, which covers the lazy
  load that re-establishes a tenant's module after a restart.
  """

  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.{Test, TestsCompiler, TestsRuntime, TestsStorage}

  setup do
    tenant = create_tenant(%{name: "EnabledState #{System.unique_integer([:positive])}"})

    # Compiled while ENABLED, so the module bakes enabled: true — the state the
    # fallback resolves to when ETS is empty.
    {:ok, test} =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "toggleable mock",
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "0" => %{
              "type" => "url",
              "operator" => "starts_with",
              "value" => "https://toggle.example.com/",
              "enabled" => true
            }
          },
          status_code: 200
        },
        authorize?: false
      )
      |> Ash.create(authorize?: false, tenant: tenant.id)

    compiled = %{
      "id" => test.id,
      "name" => test.name,
      "type" => "mock",
      "enabled" => true,
      "priority" => 100,
      "conditions" => [
        %{
          "type" => "url",
          "operator" => "starts_with",
          "pattern" => "https://toggle.example.com/"
        }
      ],
      "status_code" => 200,
      "response_text_body" => "ok"
    }

    {:ok, result} =
      TestsCompiler.compile_tests(tenant.id, [compiled],
        version: 1,
        test_type: :mock,
        runtime_toggling: true
      )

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

    {:ok, tenant: tenant, test_record: test}
  end

  # What a fresh boot looks like: no loaded modules, and an empty enabled-state
  # table — the ETS entry the UI toggle wrote is gone.
  defp simulate_restart(tenant_id, test_id) do
    :sys.replace_state(TestsRuntime, fn state ->
      %{state | loaded_modules: %{}, active_modules: %{}, failed_loads: MapSet.new()}
    end)

    :ets.delete(:tests_enabled_state, {tenant_id, test_id})
    :ok
  end

  test "a test disabled at runtime stays disabled after a restart", %{
    tenant: tenant,
    test_record: test
  } do
    # Disable through the runtime toggle: DB row + ETS overlay, no recompile.
    {:ok, _} =
      test
      |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
      |> Ash.update(authorize?: false, tenant: tenant.id)

    :ok = TestsRuntime.set_test_enabled(tenant.id, test.id, false)
    refute TestsRuntime.test_enabled?(tenant.id, test.id, true)

    simulate_restart(tenant.id, test.id)

    # Before the module is reloaded there is nothing to consult, and the
    # compile-time default is all that is left — this is the state the bug left
    # the system in permanently.
    assert TestsRuntime.test_enabled?(tenant.id, test.id, true)

    # The first request reloads the module, which now also rebuilds the overlay.
    TestsRuntime.execute_mock_match(tenant.id, request())

    refute TestsRuntime.test_enabled?(tenant.id, test.id, true),
           "a test disabled before the restart must not come back enabled"
  end

  test "an enabled test is unaffected by the resync", %{tenant: tenant, test_record: test} do
    simulate_restart(tenant.id, test.id)
    TestsRuntime.execute_mock_match(tenant.id, request())

    assert TestsRuntime.test_enabled?(tenant.id, test.id, true)
  end

  defp request do
    %{
      method: "GET",
      path: "/languages",
      host: "toggle.example.com",
      headers: %{},
      query_string: "",
      scheme: "https",
      port: 443
    }
  end
end
