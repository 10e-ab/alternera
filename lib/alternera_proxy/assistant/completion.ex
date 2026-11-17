defmodule AlterneraProxy.Assistant.Completion do
  @moduledoc """
  A suggestion for the text at the cursor of a pipeline or a test edited
  as YAML (the Text layouts, `PipelinesLive.Editor.TextMode` and
  `TestsLive.Editor.TextMode`, through `AlterneraProxyWeb.TextSuggestions`):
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
  """

  require Logger

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Assistant.Access
  alias AlterneraProxy.Assistant.Backends
  alias AlterneraProxy.Assistant.Recording
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.Pipelines.Catalogue
  alias AlterneraProxy.SystemActor

  @before_chars 8_000
  @after_chars 3_000

  @system """
  You complete text in the pipeline editor of Alternera Proxy, an HTTP proxy.
  The document is one pipeline written as YAML. Its fields: name,
  description, enabled, host_pattern, conditions, priority, deadline_ms,
  body_max_bytes, over_limit, failure_log_level, access_groups,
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
  You complete text in the test editor of Alternera Proxy, an HTTP proxy.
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
         {:ok, config} <- Backends.api_config(id, Access.settings_source(user, tenant_id, id)),
         config = Recording.route(config, tenant_id),
         adapter = Backends.adapter(id),
         request = %{
           system: system(kind),
           messages: [adapter.user_message(prompt(before, after_text))],
           tools: []
         },
         {:ok, %{text: text}} <- adapter.answer(%{config | effort: nil}, request, fn _ -> :ok end) do
      {:ok, clean(text)}
    else
      {:backend, none} when none in [nil, false] ->
        Logger.warning(
          "Text completion: switched off, or no API backend, for user #{inspect(user && user.id)} in tenant #{tenant_id}"
        )

        {:error, :not_available}

      {:error, reason} ->
        Logger.error(
          "Text completion failed for tenant #{tenant_id}: #{inspect(reason, limit: 20)}"
        )

        {:error, reason}

      # An answer of a shape the adapters do not give: an error, not a
      # crash of the task.
      other ->
        Logger.error("Text completion for tenant #{tenant_id} got #{inspect(other, limit: 20)}")

        {:error, :unexpected}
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
