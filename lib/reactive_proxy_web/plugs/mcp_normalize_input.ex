defmodule ReactiveProxyWeb.Plugs.McpNormalizeInput do
  @moduledoc """
  Wraps `AshAi.Mcp.Router` to normalize MCP tool call arguments where `input`
  arrives as a JSON string instead of a decoded map.

  Works around a bug in ash_ai 0.5.0 where `AshAi.Tools.execute/3` assumes
  `arguments["input"]` is always a map, but some MCP clients (e.g. Claude Code
  HTTP transport) may send it as a JSON-encoded string.
  """

  use Plug.Router, copy_opts_to_assign: :router_opts

  alias AshAi.Mcp.Server

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason
  )

  plug(:match)
  plug(:dispatch)

  post "/" do
    session_id = get_mcp_session_id(conn)
    params = normalize_params(conn.params)
    Server.handle_post(conn, params, session_id, conn.assigns.router_opts)
  end

  get "/" do
    session_id = get_mcp_session_id(conn)
    Server.handle_get(conn, session_id)
  end

  delete "/" do
    session_id = get_mcp_session_id(conn)
    Server.handle_delete(conn, session_id)
  end

  match _ do
    send_resp(conn, 404, "Not found")
  end

  defp get_mcp_session_id(conn) do
    case get_req_header(conn, "mcp-session-id") do
      [session_id | _] -> session_id
      [] -> nil
    end
  end

  defp normalize_params(
         %{
           "method" => "tools/call",
           "params" => %{"arguments" => %{"input" => input} = args}
         } = msg
       )
       when is_binary(input) do
    case Jason.decode(input) do
      {:ok, decoded} when is_map(decoded) ->
        put_in(msg, ["params", "arguments"], Map.put(args, "input", decoded))

      _ ->
        msg
    end
  end

  defp normalize_params(params), do: params
end
