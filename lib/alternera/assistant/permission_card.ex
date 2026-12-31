defmodule Alternera.Assistant.PermissionCard do
  @moduledoc """
  What the permission card of a proxy tool shows beyond its title
  (`Assistant.ConversationServer`), so that the user approves the call's
  effect and not a cut of its arguments. The agent writes the arguments,
  and recorded traffic it read may have talked it into them: the card is
  the guard, so nothing of the call is left off it.

  * `arguments/1`: every argument on the target line, each value cut to
    120 characters, and, when a value was cut, the whole input
    pretty-printed as the card's content.
  * `draft_changes/1`: what a draft changes against the saved document
    (`Editing.Session`'s `changes`, `Editing.DraftDiff.item/0`), for the
    card of `commit_editing_session`: a line per item with its old and new
    value.
  * `played_step/2`: the step `run_pipeline_step` would play, as the
    pipeline has it saved (its plugin and settings: the address, method,
    headers and body it sends), since the call itself names only ids.
  * `grant/3`: what *Allow in this session* covers for a tool. A tool that
    sends a request from the proxy or changes trust, access or routing
    (`ToolScope.card_group/1`: `:outbound`, `:trust`) is granted for the
    same arguments and the same shown content only; any other proxy tool
    whole.
  * `visible/1`: text with its control and bidirectional-override
    characters written out (`\\u{202E}`), so they cannot reorder or hide
    what the card shows.
  """

  require Logger

  alias Alternera.Assistant.ToolScope
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

  @inline_chars 120
  @value_chars 2_000
  @max_items 40
  @proxy_tool_prefix "mcp__alternera__"
  @per_call_groups [:outbound, :trust]

  @doc """
  `{target, change}` for a proxy tool's arguments (its `"input"`, the
  draft token already taken out): every argument as `key: value`, and the
  whole input as `%{content: json}` when a value did not fit its line.
  """
  @spec arguments(map()) :: {String.t() | nil, map() | nil}
  def arguments(args) when is_map(args) do
    pairs = Enum.map(args, fn {key, value} -> {to_string(key), inline(value)} end)

    target = Enum.map_join(pairs, ", ", fn {key, {text, _cut?}} -> "#{key}: #{text}" end)
    cut? = Enum.any?(pairs, fn {_key, {_text, cut?}} -> cut? end)

    {if(target == "", do: nil, else: target), if(cut?, do: content(args))}
  end

  @doc "`args` pretty-printed as a card's content, or nil when it does not encode."
  @spec content(map()) :: map() | nil
  def content(args) do
    case Jason.encode(args, pretty: true) do
      {:ok, json} ->
        %{content: visible(json)}

      {:error, error} ->
        Logger.warning(
          "Assistant: a card's arguments did not encode: #{inspect(error, limit: 5)}"
        )

        %{content: visible(inspect(args, limit: :infinity, printable_limit: :infinity))}
    end
  end

  @doc """
  The unsaved changes of the draft `key` (`{tenant_id, kind, document_id}`)
  as a card's content, nil when no session runs, it does not answer, or
  the draft changes nothing.
  """
  @spec draft_changes(Sessions.key()) :: map() | nil
  def draft_changes(key) do
    with pid when is_pid(pid) <- Sessions.lookup(key),
         {:ok, %{changes: [_ | _] = changes}} <- snapshot(pid, key) do
      %{content: change_lines(changes)}
    else
      _none -> nil
    end
  end

  defp snapshot(pid, key) do
    {:ok, Session.snapshot(pid)}
  catch
    :exit, reason ->
      Logger.warning(
        "Assistant: draft #{inspect(key)} not read for its save card: #{inspect(reason, limit: 5)}"
      )

      :error
  end

  @doc "The lines of `changes` (`Editing.DraftDiff.item/0`), at most #{@max_items} items."
  @spec change_lines([map()]) :: String.t()
  def change_lines(changes) do
    {shown, rest} = Enum.split(changes, @max_items)
    more = if rest == [], do: [], else: ["… #{length(rest)} more changes"]

    Enum.map_join(Enum.map(shown, &change_line/1) ++ more, "\n", & &1)
  end

  defp change_line(item) do
    what =
      [item[:kind], item[:section], item[:node], item[:field]]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map_join(" ", &to_string/1)

    case {item[:from], item[:to]} do
      {nil, nil} -> visible(what)
      {from, to} -> visible("#{what}: #{value(from)} → #{value(to)}")
    end
  end

  @doc """
  The step `step_id` of the stored pipeline `pipeline_id` in `tenant_id`,
  as a card's content: what `run_pipeline_step` sends is in its settings.
  Nil when there is no such pipeline or step (the tool refuses the call).
  """
  @spec played_step(String.t(), map()) :: map() | nil
  def played_step(tenant_id, %{"pipeline_id" => pipeline_id, "step_id" => step_id})
      when is_binary(pipeline_id) and is_binary(step_id) do
    case Ash.get(Pipeline, pipeline_id, tenant: tenant_id, actor: SystemActor.new()) do
      {:ok, %Pipeline{} = pipeline} ->
        pipeline
        |> Flow.flatten_sided()
        |> Enum.find_value(fn {node, _path, _side} -> if Node.id(node) == step_id, do: node end)
        |> case do
          nil -> nil
          node -> step_content(pipeline, node)
        end

      {:error, error} ->
        Logger.warning(
          "Assistant: pipeline #{pipeline_id} not read for its step's card: " <>
            inspect(error, limit: 5)
        )

        nil
    end
  end

  def played_step(_tenant_id, _args), do: nil

  defp step_content(pipeline, node) do
    case Jason.encode(node, pretty: true) do
      {:ok, json} ->
        %{content: visible("The step as saved in #{pipeline.name}:\n" <> json)}

      {:error, error} ->
        Logger.warning(
          "Assistant: a step of pipeline #{pipeline.id} did not encode for its card: " <>
            inspect(error, limit: 5)
        )

        nil
    end
  end

  @doc """
  What *Allow in this session* covers for `tool`, given the card's
  `target` and `change` and the call's `input`: the tool whole for a proxy
  tool, but only this call (same arguments, same shown content) for one
  that sends a request from the proxy or changes trust, access or routing;
  a built-in tool with its target, as a command or a file stands for itself.
  """
  @spec grant(String.t(), String.t() | nil, {term(), term()}) :: term()
  # Allowing saves to request drafts must not allow saves of pipelines, which
  # serve traffic at once, nor the other way round. Only the `request` under
  # "input" makes it a draft's: the tool reads none beside it.
  def grant(@proxy_tool_prefix <> "save_pipeline_text" = tool, _target, {input, _change}) do
    case input["input"] do
      %{"request" => id} when is_binary(id) and id != "" -> {tool, :request_draft}
      _pipeline -> tool
    end
  end

  def grant(@proxy_tool_prefix <> name = tool, _target, {input, change}) do
    if card_group(name) in @per_call_groups,
      do: {tool, :crypto.hash(:sha256, :erlang.term_to_binary({arguments_of(input), change}))},
      else: tool
  end

  def grant("mcp__" <> _ = tool, _target, _call), do: tool
  def grant(tool, target, _call), do: {tool, target}

  defp arguments_of(input), do: input |> shown_arguments() |> Map.delete("token")

  @doc """
  A tool call's `input` in the one form the card, the grant and the call
  itself then share. A proxy tool takes its arguments under `"input"`,
  which the MCP endpoint also reads from a JSON text
  (`Plugs.McpNormalizeInput`): that text becomes the object it holds.
  `:error` for a proxy tool's `"input"` that is no object either way, which
  no card could show. Another tool's input is returned as it is.
  """
  @spec call_input(String.t(), map()) :: {:ok, map()} | :error
  def call_input(@proxy_tool_prefix <> _, %{"input" => %{}} = input), do: {:ok, input}

  def call_input(@proxy_tool_prefix <> _, %{"input" => text} = input) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = args} -> {:ok, %{input | "input" => args}}
      _not_an_object -> :error
    end
  end

  def call_input(@proxy_tool_prefix <> _, %{"input" => other}) when other != nil, do: :error
  def call_input(_tool, input), do: {:ok, input}

  @doc """
  Every argument of an MCP tool's call: those under `"input"` with the ones
  beside it (the id of the record an update or a delete is about). When a
  name stands in both places, the input as it is, so that neither hides the
  other.
  """
  @spec shown_arguments(map()) :: map()
  def shown_arguments(%{"input" => %{} = args} = input) do
    beside = Map.delete(input, "input")

    if Enum.any?(beside, fn {key, _value} -> is_map_key(args, key) end),
      do: input,
      else: Map.merge(beside, args)
  end

  def shown_arguments(input), do: input

  defp card_group(name) do
    ToolScope.card_groups()
    |> Enum.find_value(fn {group, tools} ->
      if Enum.any?(tools, &(Atom.to_string(&1) == name)), do: group
    end)
  end

  @doc """
  `text` with every control character but newline and tab, and every
  bidirectional or zero-width formatting character, written as
  `\\u{HEX}`.
  """
  @spec visible(String.t()) :: String.t()
  def visible(text) when is_binary(text) do
    if String.valid?(text) do
      for <<char::utf8 <- text>>, into: "" do
        if hidden?(char),
          do: "\\u{" <> Integer.to_string(char, 16) <> "}",
          else: <<char::utf8>>
      end
    else
      inspect(text, binaries: :as_binaries, limit: :infinity)
    end
  end

  defp hidden?(char) when char in [?\n, ?\t], do: false
  defp hidden?(char) when char < 0x20 or char in 0x7F..0x9F, do: true
  defp hidden?(char) when char in 0x200B..0x200F or char in 0x202A..0x202E, do: true
  defp hidden?(char) when char in 0x2066..0x2069 or char == 0xFEFF, do: true
  defp hidden?(_char), do: false

  # One argument on the target line, and whether it was cut.
  defp inline(value) do
    text = visible(text(value))

    if String.length(text) > @inline_chars,
      do: {String.slice(text, 0, @inline_chars - 1) <> "…", true},
      else: {text, false}
  end

  defp value(nil), do: "(nothing)"

  defp value(value) do
    text = text(value)

    if String.length(text) > @value_chars,
      do: String.slice(text, 0, @value_chars - 1) <> "…",
      else: text
  end

  defp text(value) when is_binary(value), do: value

  defp text(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _error} -> inspect(value, limit: :infinity, printable_limit: :infinity)
    end
  end
end
