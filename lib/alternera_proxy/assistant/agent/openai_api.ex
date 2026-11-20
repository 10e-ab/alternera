defmodule AlterneraProxy.Assistant.Agent.OpenaiApi do
  @moduledoc """
  An OpenAI-compatible Chat Completions API as an assistant backend
  (`Agent.Api`): `POST <base_url>/chat/completions` with `stream: true` and
  a bearer key. One adapter serves OpenAI itself and the many services that
  speak the same API (Azure OpenAI, a local Ollama at
  `http://127.0.0.1:11434/v1`, company gateways), so the base URL and the
  model are the installation's to set; there is no default model.

  The proxy's MCP tools are sent as `function` tools. A tool call's
  arguments stream as pieces of a JSON string; they are parsed here, and a
  call whose arguments do not parse is answered with an error and never
  run. Tool results go back as one `tool` message per call, an error
  prefixed `Error:` (the API has no error flag). A reasoning setting
  (`config.effort`) goes as `reasoning_effort` only when set, since some
  services refuse the field; "none" turns a thinking model's thinking off.
  """

  @behaviour AlterneraProxy.Assistant.Agent.Api

  require Logger

  alias AlterneraProxy.Assistant.Agent.Sse
  alias AlterneraProxy.Assistant.Attachments

  @default_base_url "https://api.openai.com/v1"

  @doc "The API's address when the installation names none."
  @spec default_base_url() :: String.t()
  def default_base_url, do: @default_base_url

  @impl true
  def user_message(text), do: %{"role" => "user", "content" => text}

  @impl true
  def attachment_block(attachment), do: Attachments.openai_block(attachment)

  @impl true
  def tool_results_messages(results) do
    Enum.map(results, fn result ->
      %{
        "role" => "tool",
        "tool_call_id" => result.tool_use_id,
        "content" => if(result.is_error, do: "Error: " <> result.content, else: result.content)
      }
    end)
  end

  @impl true
  def list_models(config) do
    url = String.trim_trailing(present(config[:base_url]) || @default_base_url, "/") <> "/models"

    headers =
      if present(config[:api_key]), do: [{"authorization", "Bearer " <> config.api_key}], else: []

    Sse.get_model_ids(url, headers, req_options: Map.get(config, :req_options, []))
  end

  @impl true
  def answer(config, request, on_text) do
    body = %{
      "model" => config.model,
      "stream" => true,
      "stream_options" => %{"include_usage" => true},
      "messages" => [%{"role" => "system", "content" => request.system} | request.messages]
    }

    # A one-shot request (the Text layout's completion) has no tools, and a
    # service may refuse an empty list.
    body =
      if request.tools == [],
        do: body,
        else: Map.put(body, "tools", Enum.map(request.tools, &tool/1))

    # Only when set: a service that does not take the field may refuse it.
    body =
      if present(config[:effort]),
        do: Map.put(body, "reasoning_effort", config.effort),
        else: body

    headers =
      if present(config[:api_key]),
        do: [{"authorization", "Bearer " <> config.api_key}],
        else: []

    url =
      String.trim_trailing(present(config[:base_url]) || @default_base_url, "/") <>
        "/chat/completions"

    acc = %{text: "", calls: %{}, finish: nil, usage: %{}, error: nil, on_text: on_text}

    with {:ok, acc} <-
           Sse.post(url, headers, body, acc, &event/3, Map.get(config, :req_options, [])),
         :ok <- stream_error(acc) do
      {:ok, finish(acc)}
    end
  end

  defp tool(tool) do
    %{
      "type" => "function",
      "function" => %{
        "name" => tool.name,
        "description" => tool.description,
        "parameters" => tool.input_schema
      }
    }
  end

  # ── the stream ──────────────────────────────────────────────────────────

  defp event(_name, "[DONE]", acc), do: acc
  defp event(_name, %{"error" => error}, acc), do: %{acc | error: error}

  defp event(_name, %{} = chunk, acc) do
    acc = if chunk["usage"], do: %{acc | usage: chunk["usage"]}, else: acc

    case chunk["choices"] do
      [choice | _] ->
        delta = choice["delta"] || %{}

        acc
        |> text(delta["content"])
        |> calls(delta["tool_calls"])
        |> then(&%{&1 | finish: choice["finish_reason"] || &1.finish})

      _none ->
        acc
    end
  end

  defp event(_name, _data, acc), do: acc

  defp text(acc, piece) when is_binary(piece) and piece != "" do
    acc.on_text.(piece)
    %{acc | text: acc.text <> piece}
  end

  defp text(acc, _piece), do: acc

  # A call's id and name come with its first piece; later pieces carry only
  # more of its arguments, matched by `index`.
  defp calls(acc, pieces) when is_list(pieces) do
    Enum.reduce(pieces, acc, fn piece, acc ->
      index = piece["index"] || 0
      function = piece["function"] || %{}
      call = Map.get(acc.calls, index, %{id: nil, name: "", arguments: ""})

      call = %{
        id: piece["id"] || call.id,
        name: call.name <> (function["name"] || ""),
        arguments: call.arguments <> (function["arguments"] || "")
      }

      put_in(acc.calls[index], call)
    end)
  end

  defp calls(acc, _pieces), do: acc

  # A stream that ends with no `finish_reason` was cut off, not finished.
  defp stream_error(%{error: nil, finish: finish}) when is_binary(finish), do: :ok

  defp stream_error(%{error: nil}) do
    Logger.error("[Assistant] OpenAI-compatible API stream ended without a finish_reason")
    {:error, {:stream, :cut_off}}
  end

  defp stream_error(%{error: error}) do
    Logger.error("[Assistant] OpenAI-compatible API stream error: #{inspect(error)}")
    {:error, {:stream, error}}
  end

  defp finish(acc) do
    # A server that sends no id for a call (some Ollama builds) gets one, so
    # the call and its result still pair up on the next request.
    calls =
      acc.calls
      |> Enum.sort_by(fn {index, _call} -> index end)
      |> Enum.map(fn {index, call} ->
        %{call | id: call.id || "call_#{index}"} |> Map.put(:input, parse_input(call.arguments))
      end)

    message =
      %{"role" => "assistant", "content" => if(acc.text == "", do: nil, else: acc.text)}
      |> then(fn message ->
        case calls do
          [] ->
            message

          calls ->
            Map.put(
              message,
              "tool_calls",
              Enum.map(calls, fn call ->
                %{
                  "id" => call.id,
                  "type" => "function",
                  # Arguments that did not parse go back as an empty object,
                  # which a strict server accepts; the call is answered with
                  # an error and never run.
                  "function" => %{
                    "name" => call.name,
                    "arguments" => if(call.input, do: call.arguments, else: "{}")
                  }
                }
              end)
            )
        end
      end)

    %{
      messages: [message],
      text: acc.text,
      tool_uses: Enum.map(calls, &%{id: &1.id, name: &1.name, input: &1.input}),
      stop: stop(acc.finish, calls),
      usage: acc.usage
    }
  end

  defp parse_input(""), do: %{}

  defp parse_input(json) do
    case Jason.decode(json) do
      {:ok, %{} = input} ->
        input

      _other ->
        Logger.warning("[Assistant] a tool call's arguments from the model did not parse")
        nil
    end
  end

  # Calls cut off at the length limit are not run: their arguments are
  # likely incomplete, and the turn ends saying it was cut off.
  defp stop("length", _calls), do: :max_tokens
  defp stop(_finish, [_ | _]), do: :tool_use
  defp stop("stop", []), do: :end_turn
  defp stop("content_filter", []), do: :refusal

  defp stop(other, []) do
    Logger.warning(
      "[Assistant] OpenAI-compatible API finished with #{inspect(other)}, read as unfinished"
    )

    :other
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end
