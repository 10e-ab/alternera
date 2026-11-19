defmodule AlterneraProxy.Assistant.Turn.ContextClearing do
  @moduledoc """
  Room for a long turn on an API backend (`Assistant.Turn.Api`): when what
  a request carries passes a size, the older large tool results in the
  history are replaced by a one-line note, so the model keeps working
  within its context window instead of failing on it.

  A tool result is most of what a turn adds (a pipeline, a guide topic, a
  page of traffic) and the model has used it by the time a few more calls
  have followed. The last `@keep` results and every result under
  `@min_bytes` stay as they were; the note names the tool and its size and
  says to call it again if the model needs it.

  Clearing changes earlier messages, which ends a server's prompt cache at
  the first cleared one, so it happens in one go when the size is passed,
  and the cleared history is what the turn keeps and saves: the requests
  after it share their prefix again until the size is passed once more.

  The size counts the system prompt, the tools and the messages as JSON,
  an image or a PDF by what it costs the model
  (`Assistant.Attachments.measure/1`);
  about four bytes make a token. With the model's context window known
  (the backend's setting, `Backends.context_window?/1`, else a Claude
  model's by id) it is 60% of that window, leaving the rest for what the
  next calls add and for the answer. On a Claude model that is some 2.4
  MB, so clearing there is rare: each clearing edits earlier messages,
  which ends the provider's prompt cache at that point and invalidates
  the later thinking blocks (refused with a 400 where the API enforces
  it). Without one it is
  160,000 bytes: some 40,000 tokens, which leaves a model with a
  65,536-token window room to answer. `:assistant_clear_at_bytes` in the
  application env replaces both (tests and the eval).
  """

  alias AlterneraProxy.Assistant.Attachments

  @keep 4
  @min_bytes 1_000
  @default_at_bytes 160_000

  @doc """
  The size, in bytes, past which a request's old tool results are cleared,
  for a backend with `context_window` tokens (nil when none is set).
  """
  @spec at_bytes(pos_integer() | nil) :: pos_integer()
  def at_bytes(context_window \\ nil) do
    case Application.fetch_env(:alternera_proxy, :assistant_clear_at_bytes) do
      {:ok, bytes} -> bytes
      :error when is_integer(context_window) -> div(context_window * 4 * 6, 10)
      :error -> @default_at_bytes
    end
  end

  @doc """
  `{messages, cleared}`: `messages` with its older large tool results
  replaced when `prefix_bytes` (system prompt and tools) and the messages
  together pass `at_bytes`, and how many were replaced. Both the
  OpenAI-compatible shape (a `"tool"` message) and the Anthropic one (a
  `"tool_result"` block in a user message) are read.
  """
  @spec clear([map()], non_neg_integer(), pos_integer()) :: {[map()], non_neg_integer()}
  def clear(messages, prefix_bytes, at_bytes \\ at_bytes()) do
    if prefix_bytes + Attachments.measure(messages) <= at_bytes do
      {messages, 0}
    else
      names = tool_names(messages)
      ids = messages |> result_ids() |> Enum.drop(-@keep) |> MapSet.new()

      Enum.map_reduce(messages, 0, fn message, count ->
        clear_message(message, ids, names, count)
      end)
    end
  end

  # OpenAI-compatible: one message per result.
  defp clear_message(
         %{"role" => "tool", "tool_call_id" => id, "content" => text} = message,
         ids,
         names,
         count
       )
       when is_binary(text) do
    if clearable?(id, text, ids),
      do: {%{message | "content" => note(names[id], text)}, count + 1},
      else: {message, count}
  end

  # Anthropic: a user message of result blocks.
  defp clear_message(%{"role" => "user", "content" => blocks} = message, ids, names, count)
       when is_list(blocks) do
    {blocks, count} =
      Enum.map_reduce(blocks, count, fn
        %{"type" => "tool_result", "tool_use_id" => id, "content" => text} = block, count
        when is_binary(text) ->
          if clearable?(id, text, ids),
            do: {%{block | "content" => note(names[id], text)}, count + 1},
            else: {block, count}

        block, count ->
          {block, count}
      end)

    {%{message | "content" => blocks}, count}
  end

  defp clear_message(message, _ids, _names, count), do: {message, count}

  defp clearable?(id, text, ids),
    do: MapSet.member?(ids, id) and byte_size(text) >= @min_bytes and not cleared?(text)

  defp cleared?(text), do: String.starts_with?(text, "[Cleared")

  defp note(name, text) do
    "[Cleared to make room: the result of #{name || "a tool call"}, #{byte_size(text)} bytes. " <>
      "Call the tool again if you need it.]"
  end

  # Every tool result's id, in order.
  defp result_ids(messages) do
    Enum.flat_map(messages, fn
      %{"role" => "tool", "tool_call_id" => id} ->
        [id]

      %{"role" => "user", "content" => blocks} when is_list(blocks) ->
        for %{"type" => "tool_result", "tool_use_id" => id} <- blocks, do: id

      _message ->
        []
    end)
  end

  # Each call's tool name by its id, from the assistant messages.
  defp tool_names(messages) do
    Enum.reduce(messages, %{}, fn
      %{"role" => "assistant", "tool_calls" => calls}, acc when is_list(calls) ->
        Enum.reduce(calls, acc, fn call, acc ->
          Map.put(acc, call["id"], get_in(call, ["function", "name"]))
        end)

      %{"role" => "assistant", "content" => blocks}, acc when is_list(blocks) ->
        Enum.reduce(blocks, acc, fn
          %{"type" => "tool_use", "id" => id, "name" => name}, acc -> Map.put(acc, id, name)
          _block, acc -> acc
        end)

      _message, acc ->
        acc
    end)
  end
end
