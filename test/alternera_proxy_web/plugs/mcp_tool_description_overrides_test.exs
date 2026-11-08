defmodule AlterneraProxyWeb.Plugs.McpToolDescriptionOverridesTest do
  @moduledoc """
  A tenant's own text for a tool's description
  (`Assistant.ContextOverrides`, part `tool:<name>`) is what the MCP
  endpoint's `tools/list` answers, for any key of the tenant: an external
  client reads the same list as the hosted assistant. Another tenant
  reads the shipped description, and a tool's schema is untouched.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ContextOverrides

  setup %{conn: conn} do
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    admin = create_user(%{current_tenant_id: tenant.id})
    key = create_api_key(admin, tenant)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    %{conn: conn, tenant: tenant, admin: admin}
  end

  defp tools(conn) do
    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{}})
    conn = post(conn, "/mcp", body)
    %{"result" => %{"tools" => tools}} = decode(conn.resp_body)
    Map.new(tools, &{&1["name"], &1})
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

  test "tools/list carries the tenant's description, and the shipped one elsewhere", %{
    conn: conn,
    tenant: tenant,
    admin: admin
  } do
    shipped = tools(conn)

    assert %{"description" => shipped_description, "inputSchema" => schema} =
             shipped["list_pipelines"]

    refute shipped_description =~ "our way"

    {:ok, _} =
      ContextOverrides.put(
        tenant.id,
        "tool:list_pipelines",
        "Lists the pipelines, our way.",
        shipped_description,
        admin
      )

    edited = tools(conn)
    assert edited["list_pipelines"]["description"] == "Lists the pipelines, our way."
    assert edited["list_pipelines"]["inputSchema"] == schema
    assert edited["get_pipeline_guide"] == shipped["get_pipeline_guide"]

    # Another tenant's key reads the shipped text.
    other = create_tenant()
    member = create_user(%{current_tenant_id: other.id})
    other_key = create_api_key(member, other)

    other_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{other_key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    assert tools(other_conn)["list_pipelines"]["description"] == shipped_description

    :ok = ContextOverrides.restore(tenant.id, "tool:list_pipelines", admin)
    assert tools(conn)["list_pipelines"]["description"] == shipped_description
  end
end
