defmodule AlterneraProxy.Mcp.TestingToolsHostPatternTest do
  @moduledoc """
  The MCP `create_test` / `update_test` tools carry a test's `host_pattern`,
  `get_test` and `list_tests` report it, `"*"` stores any host as nil, and a
  pattern `AlterneraProxy.HostPattern` cannot parse is refused.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.TestingTools
  alias AlterneraProxy.TestHelpers

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  defp run(action, args, tenant) do
    TestingTools
    |> Ash.ActionInput.for_action(action, args,
      actor: AlterneraProxy.SystemActor.new(),
      tenant: tenant.id
    )
    |> Ash.run_action()
  end

  defp create_via_mcp(tenant, args) do
    run(
      :create_test,
      Map.merge(
        %{
          type: "mock",
          status_code: 200,
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        args
      ),
      tenant
    )
  end

  test "create, update, get and list carry it", %{tenant: tenant} do
    assert {:ok, created} =
             create_via_mcp(tenant, %{name: "hosted", host_pattern: "*.Example.com"})

    assert created.host_pattern == "*.Example.com"

    assert {:ok, updated} =
             run(:update_test, %{test_id: created.id, host_pattern: "api.example.com"}, tenant)

    assert updated.host_pattern == "api.example.com"

    assert {:ok, got} = run(:get_test, %{test_id: created.id}, tenant)
    assert got.host_pattern == "api.example.com"

    assert {:ok, %{tests: tests}} = run(:list_tests, %{}, tenant)
    assert [%{host_pattern: "api.example.com"}] = tests

    assert {:ok, cleared} = run(:update_test, %{test_id: created.id, host_pattern: "*"}, tenant)
    assert cleared.host_pattern == nil
  end

  test "omitted means any host", %{tenant: tenant} do
    assert {:ok, created} = create_via_mcp(tenant, %{name: "anywhere"})
    assert created.host_pattern == nil
  end

  test "a pattern that does not parse is refused", %{tenant: tenant} do
    assert {:error, error} = create_via_mcp(tenant, %{name: "broken", host_pattern: "ms..com"})
    assert inspect(error) =~ "host_pattern"
  end
end
