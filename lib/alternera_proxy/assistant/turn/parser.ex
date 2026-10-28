defmodule AlterneraProxy.Assistant.Turn.Parser do
  @moduledoc """
  Turns one stdout line of the coding agent's `--output-format stream-json`
  into an event for `AlterneraProxy.Assistant.Turn`.

  Pure functions only; the Port, the batching and the order of events are
  the turn's business. The line shapes are the agent CLI's (2.1.302,
  recorded in `test/support/fake_agent/fixtures/`):

  | line                                          | event                                  |
  |-----------------------------------------------|----------------------------------------|
  | `system`/`init`, our server connected         | `{:init, info}`                        |
  | `system`/`init`, our server missing or not connected | `{:mcp_failed, name, status}`   |
  | `stream_event` `text_delta`                   | `{:text_delta, text}`                  |
  | `stream_event` `content_block_start` tool_use | `{:tool_started, %{tool_use_id, name}}` |
  | `assistant`                                   | `{:assistant, %{text, tool_uses, usage}}` (`usage`: `ContextWindow.tokens/1`) |
  | `user` with `tool_result` blocks              | `{:tool_results, [result]}`            |
  | `result`                                      | `{:result, result}`                    |

  Everything else is `{:skip, reason}`: `:not_json` for a line that does
  not decode, `:unknown` for a `type` this module does not know, `:ignored`
  for a known line that carries nothing for the sidebar (hooks, status,
  rate-limit notices, `input_json_delta`, message framing), and `:subagent`
  for the lines of a subagent the agent started (`parent_tool_use_id` set),
  whose work the sidebar shows only through the parent's tool card.
  Unknown fields are ignored, so a newer CLI that adds fields still parses.
  """

  alias AlterneraProxy.Assistant.ContextWindow

  @server "alternera_proxy"

  @type tool_use :: %{id: String.t(), name: String.t(), input: map()}
  @type tool_result :: %{tool_use_id: String.t(), content: String.t(), is_error: boolean()}
  @type result :: %{
          subtype: String.t() | nil,
          is_error: boolean(),
          terminal_reason: String.t() | nil,
          errors: [String.t()],
          text: String.t() | nil,
          session_id: String.t() | nil,
          num_turns: non_neg_integer() | nil,
          duration_ms: non_neg_integer() | nil,
          total_cost_usd: number() | nil,
          permission_denials: [map()]
        }
  @type event ::
          {:init, map()}
          | {:mcp_failed, String.t(), String.t()}
          | {:text_delta, String.t()}
          | {:tool_started, %{tool_use_id: String.t(), name: String.t()}}
          | {:assistant,
             %{text: String.t(), tool_uses: [tool_use()], usage: non_neg_integer() | nil}}
          | {:tool_results, [tool_result()]}
          | {:result, result()}
          | {:skip, :not_json | :unknown | :ignored | :subagent}

  @doc "The MCP server name the proxy registers itself under in `--mcp-config`."
  @spec server_name() :: String.t()
  def server_name, do: @server

  @doc "Parses one line (without its newline)."
  @spec parse_line(binary()) :: event()
  def parse_line(line) do
    case Jason.decode(line) do
      {:ok, %{} = decoded} -> parse(decoded)
      _ -> {:skip, :not_json}
    end
  end

  defp parse(%{"parent_tool_use_id" => parent}) when is_binary(parent), do: {:skip, :subagent}

  defp parse(%{"type" => "system", "subtype" => "init"} = line) do
    servers = Map.get(line, "mcp_servers") || []

    case Enum.find(servers, &(&1["name"] == @server)) do
      %{"status" => "connected"} ->
        {:init,
         %{
           session_id: line["session_id"],
           model: line["model"],
           permission_mode: line["permissionMode"],
           tools: line["tools"] || [],
           mcp_servers: servers,
           version: line["claude_code_version"]
         }}

      %{"status" => status} ->
        {:mcp_failed, @server, to_string(status)}

      nil ->
        {:mcp_failed, @server, "missing"}
    end
  end

  defp parse(%{"type" => "system"}), do: {:skip, :ignored}
  defp parse(%{"type" => "rate_limit_event"}), do: {:skip, :ignored}

  defp parse(%{"type" => "stream_event", "event" => event}), do: parse_stream_event(event)

  defp parse(%{"type" => "assistant", "message" => %{"content" => content} = message})
       when is_list(content) do
    text =
      content
      |> Enum.filter(&(&1["type"] == "text"))
      |> Enum.map_join(& &1["text"])

    tool_uses =
      for %{"type" => "tool_use"} = block <- content do
        %{id: block["id"], name: block["name"], input: block["input"] || %{}}
      end

    {:assistant,
     %{text: text, tool_uses: tool_uses, usage: ContextWindow.tokens(message["usage"])}}
  end

  defp parse(%{"type" => "user", "message" => %{"content" => content}}) when is_list(content) do
    case for(%{"type" => "tool_result"} = block <- content, do: tool_result(block)) do
      [] -> {:skip, :ignored}
      results -> {:tool_results, results}
    end
  end

  defp parse(%{"type" => "user"}), do: {:skip, :ignored}

  defp parse(%{"type" => "result"} = line) do
    {:result,
     %{
       subtype: line["subtype"],
       is_error: line["is_error"] == true,
       terminal_reason: line["terminal_reason"],
       errors: List.wrap(line["errors"]),
       text: line["result"],
       session_id: line["session_id"],
       num_turns: line["num_turns"],
       duration_ms: line["duration_ms"],
       total_cost_usd: line["total_cost_usd"],
       permission_denials: List.wrap(line["permission_denials"])
     }}
  end

  defp parse(_line), do: {:skip, :unknown}

  defp parse_stream_event(%{
         "type" => "content_block_delta",
         "delta" => %{"type" => "text_delta", "text" => text}
       })
       when is_binary(text),
       do: {:text_delta, text}

  defp parse_stream_event(%{
         "type" => "content_block_start",
         "content_block" => %{"type" => "tool_use", "id" => id, "name" => name}
       }),
       do: {:tool_started, %{tool_use_id: id, name: name}}

  defp parse_stream_event(_event), do: {:skip, :ignored}

  defp tool_result(block) do
    %{
      tool_use_id: block["tool_use_id"],
      content: content_text(block["content"]),
      is_error: block["is_error"] == true
    }
  end

  # A tool result is a string or a list of content blocks; the text blocks
  # are what the agent read, other blocks (images) are named, not inlined.
  defp content_text(content) when is_binary(content), do: content

  defp content_text(content) when is_list(content) do
    Enum.map_join(content, "\n", fn
      %{"type" => "text", "text" => text} -> text
      %{"type" => type} -> "[#{type}]"
      other -> inspect(other)
    end)
  end

  defp content_text(nil), do: ""
  defp content_text(other), do: inspect(other)
end
