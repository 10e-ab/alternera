defmodule AlterneraProxy.Assistant.McpClient do
  @moduledoc """
  The proxy's own MCP endpoint as an API backend's turn reaches it
  (`AlterneraProxy.Assistant.Turn.Api`): the same HTTP endpoint, the same
  conversation key and therefore the same `Assistant.ToolScope` narrowing,
  policies and masking a CLI agent gets. Nothing here is a shortcut past
  them.

  `connect/2` opens an MCP session (`initialize`, then
  `notifications/initialized`), `list_tools/1` lists the tools the key may
  use, `call_tool/3` calls one. The endpoint answers JSON, or Server-Sent
  Events with the JSON in a `data:` line; both are read.
  """

  require Logger

  # A tool call can take as long as the proxy lets it (a scenario run, a
  # played step); the turn's own ceiling stops a turn that waits too long.
  @call_timeout_ms 15 * 60_000
  @protocol_version "2025-06-18"

  @type t :: %{url: String.t(), key: String.t(), session: String.t() | nil}
  @type tool :: %{name: String.t(), description: String.t(), input_schema: map()}

  @doc "Opens an MCP session at `url` with the conversation key `key`."
  @spec connect(String.t(), String.t()) :: {:ok, t()} | {:error, term()}
  def connect(url, key) do
    client = %{url: url, key: key, session: nil}

    request = %{
      "jsonrpc" => "2.0",
      "id" => 0,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @protocol_version,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "alternera-proxy-assistant", "version" => "1"}
      }
    }

    case post(client, request) do
      {:ok, %{"result" => _}, headers} ->
        client = %{client | session: header(headers, "mcp-session-id")}

        case post(client, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}) do
          {:ok, _body, _headers} -> {:ok, client}
          {:error, reason} -> {:error, reason}
        end

      {:ok, body, _headers} ->
        Logger.error("[Assistant] MCP initialize refused: #{inspect(rpc_error(body))}")
        {:error, {:mcp_initialize, rpc_error(body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The tools the key may use."
  @spec list_tools(t()) :: {:ok, [tool()]} | {:error, term()}
  def list_tools(client) do
    case post(client, %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}) do
      {:ok, %{"result" => %{"tools" => tools}}, _headers} when is_list(tools) ->
        {:ok,
         Enum.map(tools, fn tool ->
           %{
             name: tool["name"],
             description: tool["description"] || "",
             input_schema: tool["inputSchema"] || %{"type" => "object"}
           }
         end)}

      {:ok, body, _headers} ->
        {:error, {:mcp_tools_list, rpc_error(body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Calls `name` with `arguments`: `{text, error?}`, the text of the result's
  content items and whether the tool reported an error. A transport or
  protocol failure is reported as an error result, so the model reads it.
  """
  @spec call_tool(t(), String.t(), map()) :: {String.t(), boolean()}
  def call_tool(client, name, arguments) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 2,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => arguments}
    }

    case post(client, request) do
      {:ok, %{"result" => result}, _headers} ->
        text =
          result
          |> Map.get("content", [])
          |> Enum.flat_map(fn
            %{"text" => text} when is_binary(text) -> [text]
            _other -> []
          end)
          |> Enum.join("\n")

        {text, result["isError"] == true}

      {:ok, %{"error" => %{"message" => message}}, _headers} when is_binary(message) ->
        Logger.warning("[Assistant] MCP tool #{name} refused: #{message}")
        {message, true}

      {:ok, body, _headers} ->
        Logger.warning("[Assistant] MCP tool #{name}: unexpected answer #{inspect(body)}")
        {"The proxy's tool gave no answer.", true}

      {:error, reason} ->
        Logger.error("[Assistant] MCP tool #{name} failed: #{inspect(reason)}")
        {"The proxy's tool could not be reached.", true}
    end
  end

  defp post(client, body) do
    headers =
      [
        {"authorization", "Bearer " <> client.key},
        {"accept", "application/json, text/event-stream"}
      ] ++ if(client.session, do: [{"mcp-session-id", client.session}], else: [])

    case Req.post(client.url,
           json: body,
           headers: headers,
           retry: false,
           decode_body: false,
           receive_timeout: @call_timeout_ms
         ) do
      {:ok, %Req.Response{status: status, body: raw, headers: resp_headers}}
      when status in 200..299 ->
        {:ok, decode(raw), resp_headers}

      {:ok, %Req.Response{status: status}} ->
        Logger.error("[Assistant] MCP endpoint answered HTTP #{status}")
        {:error, {:mcp_http, status}}

      {:error, error} ->
        Logger.error("[Assistant] MCP endpoint not reached: #{inspect(error)}")
        {:error, {:mcp_unreachable, error}}
    end
  end

  # A notification is answered 202 with no body.
  defp decode(""), do: nil

  defp decode("{" <> _ = raw) do
    case Jason.decode(raw) do
      {:ok, body} -> body
      {:error, _error} -> nil
    end
  end

  defp decode(raw) when is_binary(raw) do
    raw
    |> String.split("\n")
    |> Enum.find_value(fn
      "data: " <> data -> decode(String.trim(data))
      _line -> nil
    end)
  end

  defp decode(_raw), do: nil

  defp header(headers, name) do
    case Map.get(headers, name) do
      [value | _] -> value
      _ -> nil
    end
  end

  defp rpc_error(%{"error" => error}), do: error
  defp rpc_error(body), do: body
end
