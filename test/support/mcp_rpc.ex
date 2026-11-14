defmodule AlterneraProxyWeb.McpRpc do
  @moduledoc """
  One JSON-RPC request to the proxy's MCP endpoint from a `ConnCase` test,
  answered decoded: AshAi answers JSON, or a single SSE `data:` frame,
  depending on the negotiated transport.
  """

  import Phoenix.ConnTest, only: [post: 3]

  @endpoint AlterneraProxyWeb.Endpoint

  @doc "Posts `method` with `params` to `/mcp` on `conn` and decodes the answer."
  def rpc(conn, method, params) do
    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    conn = post(conn, "/mcp", body)
    decode(conn.resp_body)
  end

  @doc "An MCP answer body, JSON or one SSE `data:` frame, decoded."
  def decode(body) do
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
end
