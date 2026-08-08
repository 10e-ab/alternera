defmodule ReactiveProxy.Mcp.TestingToolsCompileTest do
  @moduledoc """
  MCP compile_tests action: per-type compilation with the compile options
  (name, include_disabled, test_ids). async: false — shared-mode sandbox, and
  the TestsStorage compilation-status ETS cache is global.
  """
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Mcp.TestingTools
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestsStorage

  @system_actor ReactiveProxy.SystemActor.new()

  setup do
    tenant_id = create_tenant().id
    TestsStorage.init_cache()
    TestsStorage.invalidate_cache(tenant_id)
    on_exit(fn -> TestsStorage.invalidate_cache(tenant_id) end)
    %{tenant_id: tenant_id}
  end

  defp create_test_record(tenant_id, attrs) do
    default_attrs = %{
      tenant_id: tenant_id,
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      response_text_body: ~s({"ok": true}),
      conditions: %{
        "0" => %{"type" => "method", "value" => "GET"},
        "1" => %{"type" => "path", "pattern" => "/api/test", "operator" => "equals"}
      }
    }

    Test
    |> Ash.Changeset.for_create(:create, Map.merge(default_attrs, attrs), authorize?: false)
    |> Ash.create!(authorize?: false, tenant: tenant_id)
  end

  defp run_tool(action, args, tenant_id) do
    TestingTools
    |> Ash.ActionInput.for_action(action, args, actor: @system_actor, tenant: tenant_id)
    |> Ash.run_action()
  end

  test "compiles both types with a version name recorded in the stored details",
       %{tenant_id: tenant_id} do
    create_test_record(tenant_id, %{type: :mock})
    create_test_record(tenant_id, %{type: :spy, assertions: %{"status" => 200}})

    assert {:ok, result} = run_tool(:compile_tests, %{name: "rc-1"}, tenant_id)

    assert result.success
    assert result.compiled[:mock].name == "rc-1"
    assert result.compiled[:spy].name == "rc-1"

    assert {:ok, [%{name: "rc-1"}]} = TestsStorage.list_version_details_by_type(tenant_id, :mock)
    assert {:ok, [%{name: "rc-1"}]} = TestsStorage.list_version_details_by_type(tenant_id, :spy)
  end

  test "include_disabled: false compiles only enabled tests", %{tenant_id: tenant_id} do
    create_test_record(tenant_id, %{type: :mock})
    create_test_record(tenant_id, %{type: :mock, enabled: false})

    assert {:ok, result} = run_tool(:compile_tests, %{include_disabled: false}, tenant_id)

    assert result.compiled[:mock].tests_count == 1

    assert {:ok, [%{include_disabled: false}]} =
             TestsStorage.list_version_details_by_type(tenant_id, :mock)
  end

  test "test_ids selecting only mocks skips the spy pass instead of failing it",
       %{tenant_id: tenant_id} do
    mock = create_test_record(tenant_id, %{type: :mock})
    create_test_record(tenant_id, %{type: :spy, assertions: %{"status" => 200}})

    assert {:ok, result} = run_tool(:compile_tests, %{test_ids: [mock.id]}, tenant_id)

    assert result.compiled[:mock].tests_count == 1
    refute Map.has_key?(result.compiled, :spy)
  end

  test "options selecting nothing is a clean error", %{tenant_id: tenant_id} do
    create_test_record(tenant_id, %{type: :mock, enabled: false})

    assert {:error, error} =
             run_tool(:compile_tests, %{include_disabled: false}, tenant_id)

    assert inspect(error) =~ "No tests to compile"
  end
end
