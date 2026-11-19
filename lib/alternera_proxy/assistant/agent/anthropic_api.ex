defmodule AlterneraProxy.Assistant.Agent.AnthropicApi do
  @moduledoc """
  The Anthropic Messages API as an assistant backend (`Agent.Api`), over
  raw HTTP (there is no official Elixir SDK): `POST <base_url>/v1/messages`
  with `stream: true`, `x-api-key` and `anthropic-version: 2023-06-01`.

  * **Model:** `claude-opus-5-5` unless the installation names another.
    Thinking is left at the model's default (adaptive, always on for Claude
    Opus 5.5) and never shown; `effort`, when set, goes in `output_config`.
  * **History:** the assistant message goes back exactly as it streamed in,
    every content block in order, thinking blocks with their signatures
    included, since a changed earlier turn invalidates them.
  * **Tools:** the proxy's MCP tools, with `eager_input_streaming`, so a
    large tool input streams as it is written. The API then no longer
    checks the input, so it is parsed here; one that does not parse is
    answered with an error result and never run.
  * **Tool search:** when a tool comes marked `defer_loading` (the
    deferred profile, `Turn.ToolProfile`), the request adds the API's
    BM25 tool search (`tool_search_tool_bm25_20251119`), which finds
    deferred tools for the model on the server. Its `server_tool_use` and
    `tool_search_tool_result` blocks stay in the history as they came,
    and are not calls to run here. A `pause_turn` stop (a server tool
    still running) is asked again with the answer so far (`:pause`).
  * **Prompt caching:** the system prompt is one text block with a
    `cache_control` marker (the tools render before it, so it caches
    both), and a tool loop's request adds top-level `cache_control`, which
    keeps a breakpoint on the last block of the growing history. Both use
    the five-minute lifetime: the steps of a turn come seconds apart, and
    a read renews it. Usage reports the reads and writes
    (`cache_read_input_tokens`, `cache_creation_input_tokens`). The
    backend's **Prompt caching** switch (`:prompt_caching` false) leaves
    both out, for a gateway that refuses the field.
  * **Refusals:** on the models that support it the request opts into
    server-side fallback (`fallbacks: "default"`, beta
    `server-side-fallback-2026-07-01`), which reruns a declined request on
    a fallback model inside the same call. A `refusal` stop that remains
    ends the turn with the model's decline.
  """

  @behaviour AlterneraProxy.Assistant.Agent.Api

  require Logger

  alias AlterneraProxy.Assistant.Agent.Sse
  alias AlterneraProxy.Assistant.Attachments

  @default_base_url "https://api.anthropic.com"
  @default_model "claude-opus-5-5"
  @version "2023-06-01"
  @max_tokens 64_000
  # The models that take the `"default"` fallback form on the Claude API.
  @fallback_models ~w(claude-fable-5-1 claude-opus-5-5 claude-opus-5 claude-sonnet-5-5)
  @fallback_beta "server-side-fallback-2026-07-01"
  @tool_search %{"type" => "tool_search_tool_bm25_20251119", "name" => "tool_search_tool_bm25"}

  @doc "The model used when the installation names none."
  @spec default_model() :: String.t()
  def default_model, do: @default_model

  @doc "The API's address when the installation names none."
  @spec default_base_url() :: String.t()
  def default_base_url, do: @default_base_url

  @impl true
  def user_message(text), do: %{"role" => "user", "content" => text}

  @impl true
  def attachment_block(attachment), do: Attachments.anthropic_block(attachment)

  @impl true
  def tool_results_messages(results) do
    [
      %{
        "role" => "user",
        "content" =>
          Enum.map(results, fn result ->
            %{
              "type" => "tool_result",
              "tool_use_id" => result.tool_use_id,
              "content" => result.content,
              "is_error" => result.is_error
            }
          end)
      }
    ]
  end

  @impl true
  def list_models(%{api_key: key}) when key in [nil, ""] do
    Logger.error("[Assistant] Anthropic models listed with no API key")
    {:error, :no_key}
  end

  def list_models(config) do
    url =
      String.trim_trailing(present(config[:base_url]) || @default_base_url, "/") <> "/v1/models"

    Sse.get_model_ids(url, [{"x-api-key", config.api_key}, {"anthropic-version", @version}],
      params: [limit: 1000],
      req_options: Map.get(config, :req_options, [])
    )
  end

  @impl true
  def answer(%{api_key: key}, _request, _on_text) when key in [nil, ""] do
    Logger.error("[Assistant] Anthropic API called with no API key")
    {:error, :no_key}
  end

  def answer(config, request, on_text) do
    model = present(config[:model]) || @default_model
    fallback? = model in @fallback_models
    cache? = Map.get(config, :prompt_caching, true) != false

    body =
      %{
        "model" => model,
        "max_tokens" => @max_tokens,
        "stream" => true,
        "messages" => request.messages
      }
      |> put_if(system_field(request.system, cache?), "system", & &1)
      # A one-shot request (the Text layout's completion) has no tools.
      |> put_if(request.tools != [] && tools(request.tools), "tools", & &1)
      # The tool loop's growing history: automatic caching keeps one
      # breakpoint on its last block, so each step reads the steps before.
      # Not on a one-shot request, whose tail is never asked again.
      |> put_if(cache? and request.tools != [], "cache_control", fn _ ->
        %{"type" => "ephemeral"}
      end)
      |> put_if(present(config[:effort]), "output_config", &%{"effort" => &1})
      |> put_if(fallback?, "fallbacks", fn _ -> "default" end)

    headers =
      [
        {"x-api-key", config.api_key},
        {"anthropic-version", @version}
      ] ++ if(fallback?, do: [{"anthropic-beta", @fallback_beta}], else: [])

    url =
      String.trim_trailing(present(config[:base_url]) || @default_base_url, "/") <> "/v1/messages"

    acc = %{
      blocks: %{},
      stop_reason: nil,
      usage: %{},
      error: nil,
      stopped?: false,
      on_text: on_text
    }

    with {:ok, acc} <-
           Sse.post(url, headers, body, acc, &event/3, Map.get(config, :req_options, [])),
         :ok <- stream_error(acc) do
      {:ok, finish(acc)}
    end
  end

  # The system prompt as one text block marked for caching: tools render
  # before it, so the marker caches both, and that prefix stays readable
  # whatever happens to the messages after it.
  # Switched off (`:prompt_caching` false), it goes as plain text.
  defp system_field(system, true) when is_binary(system) and system != "",
    do: [%{"type" => "text", "text" => system, "cache_control" => %{"type" => "ephemeral"}}]

  defp system_field(system, false) when is_binary(system) and system != "", do: system
  defp system_field(_system, _cache?), do: nil

  # The search goes after the loaded tools and before the deferred ones:
  # the API leaves deferred tools out of the prefix it caches.
  defp tools(tools) do
    {deferred, loaded} = Enum.split_with(tools, &Map.get(&1, :defer_loading, false))
    search = if deferred == [], do: [], else: [@tool_search]
    Enum.map(loaded, &tool/1) ++ search ++ Enum.map(deferred, &tool/1)
  end

  defp tool(tool) do
    %{
      "name" => tool.name,
      "description" => tool.description,
      "input_schema" => tool.input_schema,
      "eager_input_streaming" => true
    }
    |> put_if(Map.get(tool, :defer_loading, false), "defer_loading", fn _ -> true end)
  end

  # ── the stream ──────────────────────────────────────────────────────────

  defp event(_name, %{"type" => "message_start", "message" => message}, acc),
    do: %{acc | usage: Map.merge(acc.usage, message["usage"] || %{})}

  defp event(_name, %{"type" => "content_block_start", "index" => index} = data, acc) do
    block = data["content_block"] || %{}

    block =
      case block["type"] do
        type when type in ["tool_use", "server_tool_use"] -> Map.put(block, "partial_json", "")
        _ -> block
      end

    put_in(acc.blocks[index], block)
  end

  defp event(_name, %{"type" => "content_block_delta", "index" => index, "delta" => delta}, acc) do
    case Map.fetch(acc.blocks, index) do
      {:ok, block} -> put_in(acc.blocks[index], apply_delta(block, delta, acc.on_text))
      :error -> acc
    end
  end

  defp event(_name, %{"type" => "message_delta"} = data, acc) do
    %{
      acc
      | stop_reason: get_in(data, ["delta", "stop_reason"]) || acc.stop_reason,
        usage: Map.merge(acc.usage, data["usage"] || %{})
    }
  end

  defp event(_name, %{"type" => "message_stop"}, acc), do: %{acc | stopped?: true}
  defp event(_name, %{"type" => "error", "error" => error}, acc), do: %{acc | error: error}
  defp event(_name, _data, acc), do: acc

  defp apply_delta(block, %{"type" => "text_delta", "text" => text}, on_text) do
    on_text.(text)
    Map.update(block, "text", text, &(&1 <> text))
  end

  defp apply_delta(block, %{"type" => "thinking_delta", "thinking" => thinking}, _on_text),
    do: Map.update(block, "thinking", thinking, &(&1 <> thinking))

  defp apply_delta(block, %{"type" => "signature_delta", "signature" => signature}, _on_text),
    do: Map.update(block, "signature", signature, &(&1 <> signature))

  defp apply_delta(block, %{"type" => "input_json_delta", "partial_json" => json}, _on_text),
    do: Map.update(block, "partial_json", json, &(&1 <> json))

  defp apply_delta(block, _delta, _on_text), do: block

  # A stream that ends without `message_stop` was cut off, not finished.
  defp stream_error(%{error: nil, stopped?: true}), do: :ok

  defp stream_error(%{error: nil}) do
    Logger.error("[Assistant] Anthropic API stream ended before message_stop")
    {:error, {:stream, :cut_off}}
  end

  defp stream_error(%{error: error}) do
    Logger.error("[Assistant] Anthropic API stream error: #{inspect(error)}")
    {:error, {:stream, error}}
  end

  # The assistant message as it streamed in. A tool input is parsed from its
  # streamed JSON; one that does not parse goes back as an empty object (the
  # API takes no other) and its call is answered with an error.
  defp finish(acc) do
    {content, tool_uses} =
      acc.blocks
      |> Enum.sort_by(fn {index, _block} -> index end)
      |> Enum.map_reduce([], fn {_index, block}, uses ->
        case block do
          %{"type" => "tool_use", "partial_json" => json} = block ->
            input = parse_input(json)
            block = block |> Map.delete("partial_json") |> Map.put("input", input || %{})
            {block, [%{id: block["id"], name: block["name"], input: input} | uses]}

          # A tool search: run on the server, kept as it came, input parsed.
          %{"type" => "server_tool_use", "partial_json" => json} = block ->
            {block |> Map.delete("partial_json") |> Map.put("input", parse_input(json) || %{}),
             uses}

          block ->
            {block, uses}
        end
      end)

    text =
      content
      |> Enum.filter(&(&1["type"] == "text"))
      |> Enum.map_join(&(&1["text"] || ""))

    %{
      messages: [%{"role" => "assistant", "content" => content}],
      text: text,
      tool_uses: Enum.reverse(tool_uses),
      stop: stop(acc.stop_reason),
      searches: for(%{"type" => "server_tool_use"} = block <- content, do: block["input"]),
      usage: acc.usage
    }
  end

  defp parse_input(""), do: %{}

  defp parse_input(json) do
    case Jason.decode(json) do
      {:ok, %{} = input} ->
        input

      _other ->
        Logger.warning("[Assistant] a tool input from the model did not parse as a JSON object")
        nil
    end
  end

  defp stop("tool_use"), do: :tool_use
  defp stop("end_turn"), do: :end_turn
  defp stop("stop_sequence"), do: :end_turn
  defp stop("max_tokens"), do: :max_tokens
  defp stop("refusal"), do: :refusal
  defp stop("pause_turn"), do: :pause

  defp stop(other) do
    Logger.warning("[Assistant] Anthropic API stopped for #{inspect(other)}, read as unfinished")
    :other
  end

  defp put_if(map, nil, _key, _fun), do: map
  defp put_if(map, false, _key, _fun), do: map
  defp put_if(map, value, key, fun), do: Map.put(map, key, fun.(value))

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end
