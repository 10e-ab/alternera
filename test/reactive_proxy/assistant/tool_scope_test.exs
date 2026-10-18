defmodule ReactiveProxy.Assistant.ToolScopeTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Assistant.ToolScope

  @tools ReactiveProxy.Mcp |> AshAi.Info.tools() |> Enum.map(&{&1.name, &1.resource})
  @names Enum.map(@tools, &elem(&1, 0))

  # Names and modules that suggest a tool reads traffic.
  @traffic_pattern ~r/execution|exchange|connection|websocket|passthrough|stats|run|notification|certificate_errors|recorded|preview|step/
  @traffic_modules [
    ReactiveProxy.Mcp.ProxyTools,
    ReactiveProxy.Mcp.ObservabilityTools,
    ReactiveProxy.Mcp.MetricsTools
  ]

  test "every listed tool is a declared tool" do
    for tool <-
          ToolScope.traffic_tools() ++
            ToolScope.never_for_assistant() ++ Keyword.keys(ToolScope.not_traffic()) do
      assert tool in @names, "#{tool} is not a declared MCP tool"
    end
  end

  test "the lists do not overlap" do
    lists = [
      ToolScope.traffic_tools(),
      ToolScope.never_for_assistant(),
      Keyword.keys(ToolScope.not_traffic())
    ]

    all = List.flatten(lists)
    assert length(all) == length(Enum.uniq(all))
  end

  test "every tool that could read traffic is classified (the ratchet)" do
    classified =
      ToolScope.traffic_tools() ++
        ToolScope.never_for_assistant() ++ Keyword.keys(ToolScope.not_traffic())

    suspicious =
      for {name, module} <- @tools,
          module in @traffic_modules or Regex.match?(@traffic_pattern, Atom.to_string(name)),
          name not in classified,
          # The Observatory run starters are hidden from tenants' keys by
          # their own feature gate and start the proxy's own test suites.
          name not in [
            :run_system_tests,
            :run_load_test,
            :run_conformance_tests,
            :run_download_test,
            :run_scenario
          ],
          do: name

    assert suspicious == [],
           "classify these in ToolScope (traffic, never or not_traffic): #{inspect(suspicious)}"
  end

  test "an ordinary key keeps every tool but the assistant's permission prompt" do
    expected = List.delete(@names, :assistant_permission)
    assert :assistant_permission in @names
    assert ToolScope.narrow(@names, %{conversation_id: nil}, :config_only) == expected
    assert ToolScope.narrow(@names, nil, :config_only) == expected
  end

  test "a conversation key keeps the permission prompt" do
    assert :assistant_permission in ToolScope.narrow(
             @names,
             %{conversation_id: Ecto.UUID.generate()},
             :config_only
           )
  end

  test "config_only drops traffic and the never list" do
    narrowed = ToolScope.narrow(@names, %{conversation_id: Ecto.UUID.generate()}, :config_only)

    refute :search_http_proxy_logs in narrowed
    refute :fetch_auth_profile_token in narrowed
    refute :regenerate_proxy_user in narrowed
    assert :list_pipelines in narrowed
    assert :join_editing_session in narrowed
  end

  test "masked and unmasked keep traffic, never the never list" do
    for level <- [:masked, :unmasked] do
      narrowed = ToolScope.narrow(@names, %{conversation_id: Ecto.UUID.generate()}, level)
      assert :search_http_proxy_logs in narrowed
      refute :fetch_auth_profile_token in narrowed
      refute :export_all in narrowed
    end
  end
end
