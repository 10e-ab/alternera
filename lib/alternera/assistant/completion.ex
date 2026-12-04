defmodule Alternera.Assistant.Completion do
  @moduledoc """
  A suggestion for the text at the cursor of a pipeline or a test edited
  as YAML (the Text layouts, `PipelinesLive.Editor.TextMode` and
  `TestsLive.Editor.TextMode`, through `AlterneraWeb.TextSuggestions`):
  one request to one of the assistant's API backends, without tools or a
  conversation.

  It runs on the backends the assistant runs on for the user in the
  tenant (`Assistant.Access`): offered when the assistant is offered to
  them and both switches are on, the tenant's and the user's own
  (`available?/2`), on the backend their conversations run on when it
  is an API backend, else the first API backend they may use, with that
  backend's settings (the tenant's own or the installation's) and its
  model. The coding agent CLI is not used: it starts a session for every
  question, too slow for a suggestion. The backend's reasoning effort is
  left out for the same reason.

  The model gets the text before and after the cursor (the end of the one,
  the start of the other, `@before_chars` and `@after_chars`), what the
  document is (a pipeline, with the plugins and their settings' keys from
  `Pipelines.Catalogue`; a test, with the condition types) and is told to
  take a comment just before the cursor as the user's request, and to
  answer with the text to insert alone; `clean/1` takes off a code fence it
  wraps it in anyway. One pair of switches covers both layouts.

  `next_message/3` asks for the message the user would likely send next in
  a conversation (the prompt suggestion under the sidebar's message box,
  `ConversationServer`): the last of what the user and the assistant said,
  and one short line back. It runs on the conversation's own backend,
  the coding agent included, where that backend's `"suggest_next"` switch
  is on (`Backends.suggest_next?/2`).
  """

  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Assistant.Access
  alias Alternera.Assistant.Agent.Claude
  alias Alternera.Assistant.Availability
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.Paths
  alias Alternera.Assistant.Recording
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Pipelines.Catalogue
  alias Alternera.SystemActor

  @before_chars 8_000
  @after_chars 3_000
  @row_chars 2_000
  @transcript_chars 8_000
  @line_chars 200

  @next_message_system """
  You suggest what the user of Alternera, an API and integration platform
  built around an HTTP proxy, would type next to its assistant. The
  conversation so far follows, the user's messages in <user>, the
  assistant's in <assistant>.

  Reply with the user's next message alone, as they would write it: short
  (at most about 12 words), specific to what was just said, one line, no
  quotes, no label, no explanation. Prefer the obvious next step: a yes to
  a question the assistant asked, the follow-up it offered, a check of
  what it just did. When nothing natural follows, reply with nothing.
  """

  @system """
  You complete text in the pipeline editor of Alternera, an API and integration
  platform built around an HTTP proxy.
  The document is one pipeline written as YAML. Its fields: name,
  description, enabled, host_pattern, conditions, priority, deadline_ms,
  body_max_bytes, over_limit, failure_log_level, request_body_index,
  response_body_index, access_groups,
  access_proxy_users, access_scopes, labels, parameters, context,
  and four lists of steps: before (on the request), implementation (where the
  response comes from: one continue or upstream step, or steps that make a
  response), after (on the response) and on_error. A step is
  {id, plugin, configuration, description, enabled, on_error, timeout_ms}. A
  container is {id, type: choice|try|cache}: a choice has branches
  [{when: [conditions], steps}] and otherwise; a try has steps and catches
  [{errors, when, steps, then: continue|propagate}]; a cache has steps, key,
  ttl. A Script step's configuration.source is Lua under `source: |`; it reads
  req (headers, body, query, path, method), res in after, vars, and returns
  the value for its target.

  A comment (`# ...`) on the lines just before the cursor is the user's
  request: write what it asks for, in the document's YAML, below it, and
  leave the comment as it is. Otherwise continue what the cursor is in.

  Reply with only the text to insert at <CURSOR>: no explanation, no code
  fence, nothing the document already has before or after the cursor. Keep
  the indentation of the lines around it. Insert at most about 15 lines.
  When nothing fits, reply with nothing.
  """

  @test_system """
  You complete text in the test editor of Alternera, an API and integration
  platform built around an HTTP proxy.
  The document is one test written as YAML: a mock answers the requests it
  matches with a stored response; a spy checks the answer a request it
  matches got. Its fields: name, type (mock|spy), description, enabled,
  priority (lower is tried first), host_pattern, labels, conditions (all
  must hold: [{type, operator, value, ...}]), request_headers, query_params,
  request_content_type, request_text_body (the request it was made from),
  status_code, response_headers ([{name, value, enabled}]),
  response_content_type, response_content_encoding, response_text_body,
  response_script (Lua under `response_script: |` that returns
  {status, headers, body, delay} built from req), response_delay_ms,
  concurrency_limit, queue_size, queue_timeout_ms, over_limit_status,
  answer_over_pipeline, assertions ({combinator: and|or, assertions: [...],
  groups: [...]}, what a spy checks), similarity_config, url_pattern_config,
  ignored_diff_patterns.

  A comment (`# ...`) on the lines just before the cursor is the user's
  request: write what it asks for, in the document's YAML, below it, and
  leave the comment as it is. Otherwise continue what the cursor is in.

  Reply with only the text to insert at <CURSOR>: no explanation, no code
  fence, nothing the document already has before or after the cursor. Keep
  the indentation of the lines around it. Insert at most about 15 lines.
  When nothing fits, reply with nothing.
  """

  @doc """
  Whether `user` gets suggestions in `tenant_id`: the tenant allows them
  (`TenantConfig`'s `pipeline_suggestions`), the user has not turned them
  off (the user's `pipeline_suggestions`), and the assistant runs on an API
  backend for them.
  """
  @spec available?(map() | nil, String.t() | nil) :: boolean()
  def available?(user, tenant_id),
    do: switched_on?(user, tenant_id) and backend(user, tenant_id) != nil

  defp switched_on?(%{id: _} = user, tenant_id) when is_binary(tenant_id),
    do:
      Map.get(user, :pipeline_suggestions) != false and
        TenantConfig.get(tenant_id).pipeline_suggestions

  defp switched_on?(_user, _tenant_id), do: false

  @doc """
  A suggestion for the text between `before` and `after` of a `kind`
  document (`:pipeline` or `:test`): `{:ok, text}` (possibly empty) or
  `{:error, reason}`, logged. The user is read afresh, so a switch turned
  off since the editor opened (in another tab) holds.
  """
  @spec suggest(map(), String.t(), String.t(), String.t(), :pipeline | :test) ::
          {:ok, String.t()} | {:error, term()}
  def suggest(user, tenant_id, before, after_text, kind \\ :pipeline) do
    with {:ok, user} <- reload_user(user),
         {:backend, id} when is_binary(id) <-
           {:backend, switched_on?(user, tenant_id) && backend(user, tenant_id)},
         {:ok, text} <-
           ask_api(user, tenant_id, id, nil, system(kind), prompt(before, after_text)) do
      {:ok, clean(text)}
    else
      {:backend, _none} ->
        Logger.warning(
          "Text completion: switched off, or no API backend, for user #{inspect(user && user.id)} in tenant #{tenant_id}"
        )

        {:error, :not_available}

      {:error, {:user, reason}} = error ->
        Logger.error("Text completion: user not read for tenant #{tenant_id}: #{inspect(reason)}")
        error

      # `ask_api/6` logged it.
      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Whether a conversation of `user`'s gets a suggested next message after an
  answer: its backend is still offered to them in its tenant
  (`Access.problem/3`) and that backend's `"suggest_next"` switch is on
  where its settings come from (`Backends.suggest_next?/2`, the tenant's own
  backend or the installation's).
  """
  @spec next_message_available?(map() | nil, map()) :: boolean()
  def next_message_available?(%{id: _} = user, %{backend: id, tenant_id: tenant_id})
      when is_binary(tenant_id) do
    Access.problem(user, tenant_id, id) == nil and
      Backends.suggest_next?(id, Access.settings_source(user, tenant_id, id))
  end

  def next_message_available?(_user, _conversation), do: false

  @doc """
  The message the user would likely send next in `conversation`, whose
  last rows are `rows` (`Assistant.Message`s, oldest first; only what the
  user and the assistant said is read): `{:ok, text}`, a short line or
  `""` when nothing fits, or `{:error, reason}`, logged. It runs on the
  conversation's own backend and model, without tools: an API backend in
  one request, the coding agent in a one-shot run (`Agent.Claude.suggest/5`).
  The sidebar shows it under the message box.
  """
  @spec next_message(map(), map(), [map()]) :: {:ok, String.t()} | {:error, term()}
  def next_message(user, conversation, rows) do
    case transcript(rows) do
      "" ->
        {:ok, ""}

      transcript ->
        with {:ok, text} <- ask_backend(user, conversation, transcript) do
          {:ok, clean_line(text)}
        end
    end
  end

  defp ask_backend(user, %{backend: id, tenant_id: tenant_id, model: model}, transcript) do
    source = Access.settings_source(user, tenant_id, id)
    model = Backends.effective_model(id, model, source)

    case Backends.kind(id) do
      :api ->
        ask_api_within(user, tenant_id, id, model, transcript)

      :cli ->
        case Claude.suggest(
               Availability.executable(),
               Paths.suggest_dir(),
               @next_message_system,
               transcript,
               model
             ) do
          {:ok, text} ->
            {:ok, text}

          {:error, reason} ->
            Logger.error(
              "Next-message suggestion by the coding agent failed for tenant #{tenant_id}: #{inspect(reason, limit: 20)}"
            )

            {:error, reason}
        end
    end
  end

  # A suggestion is worth nothing once the user has typed on: the API
  # request gets the coding agent's deadline (`Agent.Claude.suggest/5`)
  # rather than the adapters' 10-minute receive timeout, which applies
  # between chunks and so bounds nothing on a slow stream.
  @next_message_timeout_ms 60_000

  defp ask_api_within(user, tenant_id, id, model, transcript) do
    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        ask_api(user, tenant_id, id, model, @next_message_system, transcript)
      end)

    case Task.yield(task, @next_message_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        Logger.error(
          "Next-message suggestion on #{id} crashed for tenant #{tenant_id}: #{inspect(reason, limit: 20)}"
        )

        {:error, reason}

      nil ->
        Logger.error(
          "Next-message suggestion on #{id} for tenant #{tenant_id} took over #{@next_message_timeout_ms} ms"
        )

        {:error, :timeout}
    end
  end

  # One request, no tools, no conversation, no reasoning effort, to API
  # backend `id` as it runs for `user` in the tenant; `model` (the
  # conversation's pick) over the backend's own when given.
  defp ask_api(user, tenant_id, id, model, system, prompt) do
    with {:ok, config} <- Backends.api_config(id, Access.settings_source(user, tenant_id, id)),
         config = Recording.route(config, tenant_id),
         config = if(model, do: %{config | model: model}, else: config),
         adapter = Backends.adapter(id),
         request = %{system: system, messages: [adapter.user_message(prompt)], tools: []},
         {:ok, %{text: text}} <- adapter.answer(%{config | effort: nil}, request, fn _ -> :ok end) do
      {:ok, text}
    else
      {:error, reason} ->
        Logger.error(
          "Assistant completion on #{id} failed for tenant #{tenant_id}: #{inspect(reason, limit: 20)}"
        )

        {:error, reason}

      # An answer of a shape the adapters do not give: an error, not a
      # crash of the task.
      other ->
        Logger.error(
          "Assistant completion on #{id} for tenant #{tenant_id} got #{inspect(other, limit: 20)}"
        )

        {:error, :unexpected}
    end
  end

  # The user's and the assistant's words, newest last, each cut to
  # `@row_chars` and the whole to the newest rows that fit in
  # `@transcript_chars`.
  defp transcript(rows) do
    rows
    |> Enum.filter(&(&1.kind in [:user, :assistant] and is_binary(&1.text)))
    |> Enum.reject(&(String.trim(&1.text) == ""))
    |> Enum.map(fn row ->
      text = row.text |> String.trim() |> String.slice(0, @row_chars)
      "<#{row.kind}>\n#{text}\n</#{row.kind}>"
    end)
    |> newest_within(@transcript_chars)
    |> Enum.join("\n\n")
  end

  # The newest blocks that fit in `limit` characters together, whole: a cut
  # inside a block would leave half a tag. One block always fits, as
  # `@row_chars` is below the limit.
  defp newest_within(blocks, limit) do
    blocks
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn block, {kept, used} ->
      used = used + String.length(block) + 2

      if used <= limit + 2,
        do: {:cont, {[block | kept], used}},
        else: {:halt, {kept, used}}
    end)
    |> elem(0)
  end

  @doc """
  The model's answer as a suggested message: one line, quotes around it
  and a leading label taken off, nothing when it is longer than a message
  box line could hold (`@line_chars`). A model may answer in the
  transcript's own form: the message inside a `<user>` block is the
  answer, and a turn written as `<assistant>` is no suggestion.
  """
  @spec clean_line(String.t()) :: String.t()
  def clean_line(text) when is_binary(text) do
    line =
      text
      |> clean()
      |> unwrap_transcript_tags()
      |> String.split("\n", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.find("", &(&1 != ""))
      |> String.replace(~r/^(user|you|suggestion|next message)\s*:\s*/i, "")
      |> String.trim()
      |> String.trim(~s("))
      |> String.trim()

    if String.length(line) > @line_chars, do: "", else: line
  end

  # The transcript tags (`transcript/1`) out of an answer that copied
  # them: what a `<user>` block holds, nothing for a turn the model wrote
  # as the assistant, and any stray tag left alone on its line removed.
  defp unwrap_transcript_tags(text) do
    cond do
      match = Regex.run(~r{<user>(.*?)(?:</user>|\z)}s, text, capture: :all_but_first) ->
        hd(match)

      Regex.match?(~r{\A\s*<assistant>}, text) ->
        ""

      true ->
        String.replace(text, ~r{</?(?:user|assistant)>}, "")
    end
  end

  defp reload_user(%{id: id}) do
    case Ash.get(User, id, actor: SystemActor.new()) do
      {:ok, user} -> {:ok, user}
      {:error, error} -> {:error, {:user, error}}
    end
  end

  # The backend a conversation of the user's would run on here
  # (`Access.for_user/2`) when it is an API backend, else the first API
  # backend they may use, or nil.
  defp backend(%{id: _} = user, tenant_id) when is_binary(tenant_id) do
    if Access.offered?(user, tenant_id) do
      api = user |> Access.usable(tenant_id) |> Enum.filter(&(Backends.kind(&1) == :api))
      chosen = Access.for_user(user, tenant_id)
      if chosen in api, do: chosen, else: List.first(api)
    end
  end

  defp backend(_user, _tenant_id), do: nil

  defp prompt(before, after_text) do
    before = String.slice(before, -@before_chars, @before_chars)
    after_text = String.slice(after_text, 0, @after_chars)
    "<document>\n" <> before <> "<CURSOR>" <> after_text <> "\n</document>"
  end

  defp system(:pipeline), do: @system <> plugins()
  defp system(:test), do: @test_system <> condition_types()

  # The condition types and their keys.
  defp condition_types do
    lines =
      Catalogue.vocabulary().conditions.match
      |> Enum.uniq_by(& &1.type)
      |> Enum.map(fn condition ->
        keys = condition |> Map.get(:keys, %{}) |> Map.keys() |> Enum.join(", ")
        "- #{condition.type} (#{Enum.join(Map.get(condition, :operators) || [], "|")}): #{keys}"
      end)

    "\nThe condition types, their operators and keys:\n" <> Enum.join(lines, "\n")
  end

  # The plugins and their settings' keys, an enum's values with them.
  defp plugins do
    lines =
      Enum.map(Catalogue.plugins(), fn plugin ->
        settings =
          Enum.map_join(plugin.settings, ", ", fn
            %{key: key, values: [_ | _] = values} -> "#{key} (#{Enum.join(values, "|")})"
            %{key: key} -> key
          end)

        "- #{plugin.id} (#{Enum.join(plugin.sides, ", ")}): #{settings}"
      end)

    "\nThe plugins, the sides they run on and their configuration keys:\n" <>
      Enum.join(lines, "\n")
  end

  @doc "The model's answer as the text to insert: a code fence around it taken off."
  @spec clean(String.t()) :: String.t()
  def clean(text) when is_binary(text) do
    case String.split(text, "\n") do
      ["```" <> _lang | rest] ->
        rest
        |> Enum.reverse()
        |> Enum.drop_while(&(String.trim(&1) in ["```", ""]))
        |> Enum.reverse()
        |> Enum.join("\n")

      _plain ->
        text
    end
  end
end
