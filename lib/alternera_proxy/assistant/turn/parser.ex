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
  | `system`/`task_started` (2.1.328)             | `{:task_started, task}`                |
  | `system`/`task_notification` (2.1.328)        | `{:task_ended, ending}`                |

  A task is a subagent the agent started (the Agent tool); one started in
  the background (`is_backgrounded`) keeps working after the agent's
  `result` line, and the agent exits only once it has ended (its
  `task_notification`, status `completed`, `failed` or `stopped`).

  Everything else is `{:skip, reason}`: `:not_json` for a line that does
  not decode, `:unknown` for a `type` this module does not know, `:ignored`
  for a known line that carries nothing for the sidebar (hooks, status,
  rate-limit notices, `input_json_delta`, message framing), and `:subagent`
  for the lines of a subagent the agent started (`parent_tool_use_id` set),
  whose work the sidebar shows only through the parent's tool card, and
  `:synthetic` for the CLI's own "No response requested." (model
  `<synthetic>`) when it answers a task's notification by itself.
  Unknown fields are ignored, so a newer CLI that adds fields still parses.
  """

  alias AlterneraProxy.Assistant.ContextWindow

  @server "alternera_proxy"
  @no_response "No response requested."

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
          permission_denials: [map()],
          queued_turns: non_neg_integer()
        }
  @type task :: %{
          task_id: String.t(),
          description: String.t() | nil,
          subagent_type: String.t() | nil,
          backgrounded?: boolean()
        }
  @type ending :: %{
          task_id: String.t(),
          status: String.t(),
          summary: String.t() | nil,
          reason: String.t() | nil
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
          | {:task_started, task()}
          | {:task_ended, ending()}
          | {:skip, :not_json | :unknown | :ignored | :subagent | :synthetic}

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

  defp parse(%{"type" => "system", "subtype" => "task_started", "task_id" => id} = line)
       when is_binary(id) do
    {:task_started,
     %{
       task_id: id,
       description: string_or_nil(line["description"]),
       subagent_type: string_or_nil(line["subagent_type"]),
       backgrounded?: line["is_backgrounded"] == true
     }}
  end

  defp parse(%{"type" => "system", "subtype" => "task_notification", "task_id" => id} = line)
       when is_binary(id) do
    {:task_ended,
     %{
       task_id: id,
       status: string_or_nil(line["status"]) || "completed",
       summary: string_or_nil(line["summary"]),
       reason: string_or_nil(line["reason"])
     }}
  end

  defp parse(%{"type" => "system"}), do: {:skip, :ignored}

  # The CLI's own answer to a task notification nothing waits for (a
  # resumed session delivers a task's end left from before, then the user's
  # message): not the model's, and not an answer to the user.
  defp parse(%{
         "type" => "assistant",
         "message" => %{
           "model" => "<synthetic>",
           "content" => [%{"type" => "text", "text" => text}]
         }
       })
       when text == @no_response,
       do: {:skip, :synthetic}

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
       permission_denials: List.wrap(line["permission_denials"]),
       # Turns the CLI still has to run in this process (a message queued
       # behind a task notification it answered first): more is coming.
       queued_turns:
         if(is_integer(line["queued_turn_count"]), do: line["queued_turn_count"], else: 0)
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

  defp string_or_nil(value) when is_binary(value) and value != "", do: value
  defp string_or_nil(_value), do: nil
end
