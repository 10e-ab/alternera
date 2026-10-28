defmodule AlterneraProxyWeb.Plugs.McpFeatureFlagToolsTest do
  @moduledoc """
  Scenarios are an unfinished feature behind `Features.scenarios_enabled?/0`,
  and the Observatory is off by default behind `Features.observatory_enabled?/0`.
  `McpNormalizeInput` narrows the router's tool allowlist per request, so with
  a flag off its tools are neither listed by `tools/list` nor callable through
  `tools/call`; with it on they are both.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Plugs.McpNormalizeInput

  @scenario_tools ~w(list_scenarios get_scenario create_scenario update_scenario
                     delete_scenario run_scenario list_scenario_executions)

  @observatory_tools ~w(list_system_test_files run_system_tests list_conformance_suites
                        run_conformance_tests run_download_test list_load_test_options
                        run_load_test list_observatory_targets list_observatory_schedules
                        list_test_runs get_test_run get_test_run_failures get_test_run_metrics)

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{})
    create_membership(user, tenant)
    key = create_api_key(user, tenant)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    %{conn: conn, tenant: tenant}
  end

  defp rpc(conn, method, params) do
    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    conn = post(conn, "/mcp", body)
    decode(conn.resp_body)
  end

  # AshAi answers JSON, or a single SSE `data:` frame, depending on the
  # negotiated transport.
  defp decode(body) do
    case Jason.decode(body) do
      {:ok, decoded} ->
        decoded

      {:error, _} ->
        body
        |> String.split("\n")
        |> Enum.find_value(fn
          "data: " <> json -> Jason.decode!(json)
          _ -> nil
        end)
    end
  end

  defp listed_tool_names(conn) do
    %{"result" => %{"tools" => tools}} = rpc(conn, "tools/list", %{})
    Enum.map(tools, & &1["name"])
  end

  test "with scenarios off, tools/list omits every scenario tool", %{conn: conn} do
    set_feature_flag(:scenarios_enabled, false)

    names = listed_tool_names(conn)

    assert "list_tests" in names
    assert Enum.filter(names, &(&1 in @scenario_tools)) == []
  end

  test "with scenarios off, tools/call to a scenario tool is refused", %{conn: conn} do
    set_feature_flag(:scenarios_enabled, false)

    response = rpc(conn, "tools/call", %{name: "list_scenarios", arguments: %{input: %{}}})

    refute Map.has_key?(response, "result") and not response["result"]["isError"],
           "expected a refusal, got #{inspect(response)}"
  end

  test "with scenarios on, tools/list includes the scenario tools", %{conn: conn} do
    set_feature_flag(:scenarios_enabled, true)

    names = listed_tool_names(conn)

    # AshAi also filters by what the actor may run; the read tools are
    # always open to a member, so they stand in for the whole set.
    assert "list_scenarios" in names
    assert "get_scenario" in names
    assert "list_scenario_executions" in names
  end

  test "with the Observatory off, tools/list omits every Observatory tool", %{conn: conn} do
    set_feature_flag(:observatory_enabled, false)

    names = listed_tool_names(conn)

    assert "list_tests" in names
    assert Enum.filter(names, &(&1 in @observatory_tools)) == []
  end

  test "with the Observatory off, tools/call to an Observatory tool is refused", %{conn: conn} do
    set_feature_flag(:observatory_enabled, false)

    response = rpc(conn, "tools/call", %{name: "list_test_runs", arguments: %{input: %{}}})

    refute Map.has_key?(response, "result") and not response["result"]["isError"],
           "expected a refusal, got #{inspect(response)}"
  end

  test "with the Observatory on, tools/list includes the Observatory tools", %{conn: conn} do
    set_feature_flag(:observatory_enabled, true)

    names = listed_tool_names(conn)

    # The read tools are open to any member; the target and schedule lists
    # are super_admin-only, so they stand outside this check.
    assert "list_test_runs" in names
    assert "get_test_run" in names
    assert "list_conformance_suites" in names
  end

  describe "available_tools/1" do
    test "drops only the scenario tools, and only while the flag is off" do
      tools = [:list_tests, :list_scenarios, :run_scenario, :list_pipelines]

      set_feature_flag(:scenarios_enabled, false)
      assert McpNormalizeInput.available_tools(tools) == [:list_tests, :list_pipelines]

      set_feature_flag(:scenarios_enabled, true)
      assert McpNormalizeInput.available_tools(tools) == tools
    end

    test "drops only the Observatory tools, and only while the flag is off" do
      tools = [:list_tests, :run_load_test, :list_observatory_targets, :list_pipelines]

      set_feature_flag(:observatory_enabled, false)
      assert McpNormalizeInput.available_tools(tools) == [:list_tests, :list_pipelines]

      set_feature_flag(:observatory_enabled, true)
      assert McpNormalizeInput.available_tools(tools) == tools
    end
  end
end
