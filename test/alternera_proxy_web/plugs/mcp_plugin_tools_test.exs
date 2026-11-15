defmodule AlterneraProxyWeb.Plugs.McpPluginToolsTest do
  @moduledoc """
  The MCP tools plugins add (`Plugin.Provisional.Tools`,
  `Pipelines.PluginTools`, `Mcp.PluginTools`): the Camel plugin's two are
  listed and callable while it is installed, and neither while it is not.
  What the tools answer against a running host is in
  `Plugins.CamelWrittenTest`.

  async: false — installing the experimental plugins is the application env.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.McpRpc

  alias AlterneraProxy.Assistant.ToolScope
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.PluginTools
  alias AlterneraProxy.Plugins.Camel

  @camel_tools ~w(camel_check_route camel_describe_host)

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{})
    create_membership(user, tenant)
    key = create_api_key(user, tenant, %{role: :tenant_admin})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    previous = Application.get_env(:alternera_proxy, :experimental_plugins)

    on_exit(fn -> Application.put_env(:alternera_proxy, :experimental_plugins, previous) end)

    %{conn: conn, tenant: tenant}
  end

  defp listed(conn) do
    %{"result" => %{"tools" => tools}} = rpc(conn, "tools/list", %{})
    Map.new(tools, &{&1["name"], &1})
  end

  test "the build knows the Camel plugin's tools, each with its access" do
    camel = Enum.filter(PluginTools.all(), &(&1.plugin == Camel))

    assert Enum.map(camel, &{Atom.to_string(&1.name), &1.access}) == [
             {"camel_check_route", :editing},
             {"camel_describe_host", :config}
           ]

    assert :camel_check_route in PluginTools.names(:editing)
    assert :camel_describe_host in PluginTools.names(:config)
  end

  test "the assistant is offered them without a card" do
    for name <- [:camel_check_route, :camel_describe_host] do
      assert name in ToolScope.offered()
      assert name in ToolScope.pre_approved()
      refute name in ToolScope.needs_card()
    end
  end

  test "the check takes a tenant admin, the describe any role", %{tenant: tenant} do
    viewer = member_with_key(tenant, :log_viewer)

    run = fn tool ->
      AlterneraProxy.Mcp.PluginTools
      |> Ash.ActionInput.for_action(tool, %{host: "nosuch", definition: "- route: {}"},
        actor: viewer,
        tenant: tenant.id
      )
      |> Ash.run_action()
    end

    Application.put_env(:alternera_proxy, :experimental_plugins, true)

    assert {:error, %Ash.Error.Forbidden{}} = run.(:camel_check_route)
    assert {:error, error} = run.(:camel_describe_host)
    refute match?(%Ash.Error.Forbidden{}, error)
  end

  test "installed, they are listed with their arguments and answer a call", %{conn: conn} do
    Application.put_env(:alternera_proxy, :experimental_plugins, true)

    tools = listed(conn)
    assert Enum.all?(@camel_tools, &Map.has_key?(tools, &1))

    properties = get_in(tools, ["camel_check_route", "inputSchema", "properties", "input"])
    assert properties["required"] |> Enum.sort() == ["definition", "host"]

    response =
      rpc(conn, "tools/call", %{name: "camel_describe_host", arguments: %{input: %{}}})

    assert %{"result" => %{"content" => [%{"text" => text}]}} = response
    refute response["result"]["isError"]
    # No Camel host is configured for the test suite.
    assert %{"hosts" => []} = Jason.decode!(text)
  end

  test "not installed, they are neither listed nor callable", %{conn: conn} do
    Application.put_env(:alternera_proxy, :experimental_plugins, false)

    assert PluginTools.installed_names(PluginRegistry.all()) == []
    refute Enum.any?(@camel_tools, &Map.has_key?(listed(conn), &1))

    response =
      rpc(conn, "tools/call", %{name: "camel_describe_host", arguments: %{input: %{}}})

    refute Map.has_key?(response, "result") and not response["result"]["isError"]
  end

  test "the action refuses a call while the plugin is not installed", %{tenant: tenant} do
    Application.put_env(:alternera_proxy, :experimental_plugins, false)

    assert {:error, error} =
             AlterneraProxy.Mcp.PluginTools
             |> Ash.ActionInput.for_action(:camel_describe_host, %{})
             |> Ash.run_action(tenant: tenant.id, authorize?: false)

    assert Exception.message(error) =~ "its plugin is not installed"
  end
end
