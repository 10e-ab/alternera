defmodule AlterneraWeb.Plugs.McpRenamedToolsTest do
  @moduledoc """
  A tool that was renamed (`Assistant.RenamedTools`): not listed under its old
  name, still answering a client's own key there, off for a tenant that had
  turned it off, and refused to a conversation of the assistant.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import AlterneraWeb.McpRpc

  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.RenamedTools

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{})
    create_membership(user, tenant)
    %{conn: with_key(conn, create_api_key(user, tenant)), tenant: tenant, user: user}
  end

  defp with_key(conn, key) do
    conn
    |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json, text/event-stream")
  end

  defp names(conn) do
    %{"result" => %{"tools" => tools}} = rpc(conn, "tools/list", %{})
    Enum.map(tools, & &1["name"])
  end

  defp call(conn, tool),
    do:
      rpc(conn, "tools/call", %{
        name: tool,
        arguments: %{input: %{type: "no-such-type", title: "Orders"}}
      })

  test "the new name is listed, and both reach the tool", %{conn: conn} do
    assert "create_request" in names(conn)
    refute "start_request" in names(conn)

    for tool <- ["create_request", "start_request"],
        do: assert(inspect(call(conn, tool)) =~ "Request type not found: no-such-type")
  end

  test "the old draft tools take the request as they did, and no other tool does", ctx do
    conn = with_key(build_conn(), create_api_key(ctx.user, ctx.tenant, %{role: :developer}))
    id = Ecto.UUID.generate()

    ask = fn tool, input ->
      inspect(rpc(conn, "tools/call", %{name: tool, arguments: %{input: input}}))
    end

    for {old, now} <- [
          {"start_request_draft", "create_pipeline_draft"},
          {"discard_request_draft", "discard_pipeline_draft"}
        ] do
      reached = ask.(now, %{request: id, pipeline_id: "Orders"})
      assert reached =~ "No pipeline is named"

      assert ask.(old, %{request_id: id, pipeline_id: "Orders"}) == reached
      assert ask.(old, Jason.encode!(%{request_id: id, pipeline_id: "Orders"})) == reached
      assert ask.(old, %{request: id, pipeline_id: "Orders"}) == reached

      # The tool of today, and a call with both, are not guessed at.
      assert ask.(now, %{request_id: id, pipeline_id: "Orders"}) =~ "request_id"
      assert ask.(old, %{request_id: id, request: id, pipeline_id: "Orders"}) =~ "request_id"
    end
  end

  test "a batch of a client's own key takes the old name too", %{conn: conn} do
    message = %{
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: %{name: "start_request", arguments: %{input: %{type: "no-such-type", title: "O"}}}
    }

    assert post(conn, "/mcp", Jason.encode!([message])).resp_body =~ "Request type not found"
  end

  test "turned off under its old name it stays off, until it is turned on", ctx do
    actor = Alternera.SystemActor.new()
    {:ok, _} = ContextOverrides.disable(ctx.tenant.id, "tool:start_request", actor)

    refute "create_request" in names(ctx.conn)

    for tool <- ["create_request", "start_request"],
        do: refute(inspect(call(ctx.conn, tool)) =~ "Request type not found")

    :ok = ContextOverrides.enable(ctx.tenant.id, "tool:create_request", actor)
    assert "create_request" in names(ctx.conn)
    assert {:ok, []} = ContextOverrides.list_switches(ctx.tenant.id)
  end

  test "what a tenant wrote for the old name is the new one's, and its own text wins", ctx do
    actor = Alternera.SystemActor.new()
    put = &ContextOverrides.put(ctx.tenant.id, &1, &2, "shipped", actor)
    {:ok, _} = put.("tool:start_request", "Ours, before.")
    assert %{text: "Ours, before."} = ContextOverrides.get(ctx.tenant.id, "tool:create_request")

    {:ok, _} = put.("tool:create_request", "Ours, now.")
    assert %{text: "Ours, now."} = ContextOverrides.get(ctx.tenant.id, "tool:create_request")

    :ok = ContextOverrides.restore(ctx.tenant.id, "tool:create_request", actor)
    assert ContextOverrides.get(ctx.tenant.id, "tool:create_request") == nil
  end

  test "an import with a text under both names keeps the new one's", ctx do
    row = &%{"part" => &1, "text" => &2, "shipped_hash" => ContextOverrides.hash("shipped")}
    rows = [row.("tool:create_request", "Now."), row.("tool:start_request", "Before.")]

    assert {:ok, 2} =
             ContextOverrides.import(ctx.tenant.id, rows, Alternera.SystemActor.new())

    assert %{text: "Now."} = ContextOverrides.get(ctx.tenant.id, "tool:create_request")
  end

  test "each old name leads to one tool that is there", %{conn: conn} do
    assert RenamedTools.current("start_request") == "create_request"
    assert RenamedTools.current("start_request_draft") == "create_pipeline_draft"
    assert RenamedTools.current("discard_request_draft") == "discard_pipeline_draft"
    assert RenamedTools.current("list_requests") == "list_requests"

    assert RenamedTools.keys("tool:create_request") == [
             "tool:create_request",
             "tool:start_request"
           ]

    assert "list_requests" in names(conn)
  end

  test "an argument a tool does not have is refused, not left out", ctx do
    conn = with_key(build_conn(), create_api_key(ctx.user, ctx.tenant, %{role: :developer}))

    # Left out, the save would be of the pipeline itself.
    answer =
      rpc(conn, "tools/call", %{
        name: "save_pipeline_text",
        arguments: %{input: %{request_id: Ecto.UUID.generate(), text: "name: Orders"}}
      })

    assert inspect(answer) =~ "request_id"
    assert inspect(answer) =~ ~r/no such|invalid|unknown/i
  end
end
