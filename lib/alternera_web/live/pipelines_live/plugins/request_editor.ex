defmodule AlterneraWeb.PipelinesLive.Plugins.RequestEditor do
  @moduledoc """
  Editor for a Request step's settings (`Alternera.Plugins.Request`),
  mounted by the pipeline editor once per step:

    * **Method** (a select) and **URL** (text). The URL's scheme, host and
      port are fixed (`Plugins.Request.origin/1`), checked as typed: a URL
      without a fixed origin is flagged under the field
      (`<prefix>-url-error`) and refused on save.
    * **Headers**, name and value rows (values are templates), added with
      `add_header` and removed with `remove_header`. A row without a name
      is kept as typed and refused by name on save, as in the Respond
      editor. A name suggests the common request headers and a value the
      typical values of its row's header (`Editor.HeaderSuggestions`) beside
      the `${…}` references (`Editor.TemplateSuggestions.json/2`), which
      the URL suggests too.
    * **Send a body** and **From** (`source`, optional: without it the call
      has no body), the `LocationPicker` the Transform editor uses, bounded
      by the side of the step's section, and stored explicitly: the
      picker's default (the side's whole body) is a real choice here, not
      the absence of one.
    * **To** (`targets`), the `TargetList`: which of the response body,
      status and headers (`Plugins.Request.outputs/0`) go where, one row
      each. A step stored with the single `target` it had before shows as
      one Body row and is saved back as `targets` once edited. A header
      row's name is suggested from the step's played call or saved output
      (`played_header_names`), else the preview exchange's response
      headers, else common ones (`TargetList.key_suggestions/2`).
    * **Proxy user**, a select of the tenant's proxy users granted to
      pipelines (`ProxyUser.granted_proxy_users/1`, `granted_proxy_users`
      from the pipeline editor); without any, a note says a tenant admin
      must grant "Pipelines may act as this user" first
      (`<prefix>-no-proxy-users`). A stored user that is no longer granted
      is shown by its id and refused on save.
    * **Success statuses** (comma-separated: `2xx`, `201`, `200-204`;
      blank is the default, `2xx`) and **Follow redirects**.
    * **Authorize with the auth profile for this URL** (`authorize`,
      stored as `true`, absent when off, as Follow redirects; each is a
      select of From Configuration / On / Off while a Configuration step
      may set it, Off then stored as `false`): the call
      carries the token of the tenant's auth profile for its URL, the one a
      replay to that URL uses; a 401 gets one more call with a new token.
    * **Send traceparent** (`trace_context`): as the tenant's setting (the
      default, stored as the key's absence), always or never; while a
      Configuration step may set it, a first choice From Configuration is
      the key's absence and the tenant's setting is stored. While it may
      be sent and a header row names `traceparent` or `tracestate`, a note
      says the proxy replaces them (`<prefix>-trace-context-header-note`).
    * **Retry**, behind its own toggle (`Editor.StepFields.disclosure/1`): max
      attempts, delay, backoff, each attempt's own timeout and the outcomes
      retried.

  Every field a Configuration step may set says so while empty
  (`Plugin.Editor.ByMatch`): a "From Configuration" placeholder, a first
  method choice "From Configuration (GET)" that leaves `method` out, a
  note under an empty URL and a hint under no headers.

  The step's Timeout (ms) is the pipeline editor's, under Advanced, as on
  every step.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings` (with the section's side in `direction`), `errors`,
  `setting_errors` (the same errors by key: From's and the To list's are
  shown where they are),
  `read_only`, `json_paths`, `name_hints`, `steps_before`, `played_header_names`,
  `granted_proxy_users` and `notify`. Every field reports as it is typed
  (`change`, its own `phx-change` inside the pipeline form, `_target`
  naming it); From reports through `location`, the To list through
  `targets`, `add_target` and `remove_target`. The new settings go to the pipeline editor
  with `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraWeb, :live_component
  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]
  require Logger

  alias Alternera.Plugin.Editor.ByMatch
  alias Alternera.Plugin.Editor.HeaderSuggestions
  alias Alternera.Plugin.Editor.LocationPicker
  alias Alternera.Plugin.Editor.StatusSuggestions
  alias Alternera.Plugin.Editor.TargetList
  alias Alternera.Plugin.Editor.TemplateSuggestions
  alias Alternera.Plugins.Request
  alias Alternera.Settings
  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.Editor.StepFields

  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)
  @backoffs [{"None", "none"}, {"Linear", "linear"}, {"Exponential", "exponential"}]
  @retry_on [
    {"5xx", "5xx"},
    {"4xx", "4xx"},
    {"connection", "Connection"},
    {"timeout", "Timeout"},
    {"unavailable", "Unavailable"},
    {"tls", "TLS"}
  ]
  @retry_on_kinds Enum.map(@retry_on, &elem(&1, 0))

  # The retry a step without one is shown with (`Plugins.Request.init/1`'s
  # defaults): one attempt, so nothing is retried until Max attempts says so.
  @default_retry %{
    "max_attempts" => 1,
    "delay_ms" => 0,
    "backoff" => "none",
    "on" => ["5xx", "connection", "timeout"]
  }

  @keys ~w(direction method url headers source targets proxy_user_id success_statuses
           follow_redirects authorize trace_context retry)

  # "tenant" is the default and is stored as the key's absence.
  @trace_contexts [{"As the tenant's setting", "tenant"}, {"Always", "send"}, {"Never", "off"}]
  @trace_context_values Enum.map(@trace_contexts, &elem(&1, 1))
  @trace_headers ~w(traceparent tracestate)

  @fixed_origin "The scheme, host and port take no ${…} and no secret; " <>
                  "a plain variable ({{NAME}}) may name the host or port"

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-sm"

  @doc """
  The settings a Request step added from a picker starts with: a GET to
  `https://` (to be completed), one To row writing the response body to the
  variable `response`, success on `2xx`, and the proxy user preselected
  only when exactly one is granted.
  """
  @spec initial_settings([map()]) :: map()
  def initial_settings(granted_proxy_users) do
    settings = %{
      "method" => "GET",
      "url" => "https://",
      "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "response"}}],
      "success_statuses" => ["2xx"]
    }

    case granted_proxy_users do
      [%{id: id}] -> Map.put(settings, "proxy_user_id", id)
      _none_or_several -> settings
    end
  end

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:setting_errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:editing_in, fn -> nil end)
     |> assign_new(:json_paths, fn -> %{} end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign_new(:steps_before, fn -> [] end)
     |> assign_new(:played_header_names, fn -> [] end)
     |> assign_new(:granted_proxy_users, fn -> [] end)
     |> assign_new(:configured, fn -> %{} end)
     |> assign_new(:statuses_text, fn -> nil end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "RequestEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    value = Map.fetch!(params, name)
    settings = settings(socket.assigns.settings)

    case {String.replace_prefix(name, socket.assigns.prefix <> "-", ""), value} do
      {field, value} when is_binary(value) -> field_change(socket, settings, field, value)
      {field, _value} -> ignore(socket, field)
    end
  end

  # From: the kind select or the name/path field. It stays stored
  # explicitly (the picker drops a role set to its side's whole body,
  # which for a Request is a choice like any other).
  def handle_event("location", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    side = side(settings)

    case LocationPicker.changed(params, prefix, settings, side) do
      {:ok, changed} ->
        changed =
          if Map.has_key?(settings, "source"),
            do:
              Map.put_new(changed, "source", %{
                "in" => LocationPicker.default_body("source", side)
              }),
            else: changed

        put_settings(socket, changed)

      :error ->
        Logger.warning("RequestEditor ignored a location change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  # A To row's output, key or location.
  def handle_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(
           params,
           prefix,
           settings["targets"],
           side(settings),
           Request.outputs()
         ) do
      {:ok, rows} ->
        put_settings(socket, Map.put(settings, "targets", rows))

      :error ->
        Logger.warning("RequestEditor ignored a To row change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  def handle_event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)
    rows = TargetList.add(settings["targets"], Request.outputs())
    put_settings(socket, Map.put(settings, "targets", rows))
  end

  def handle_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(settings["targets"], row) do
      {:ok, rows} -> put_settings(socket, Map.put(settings, "targets", rows))
      :error -> ignore(socket, "remove_target #{inspect(row)}")
    end
  end

  def handle_event("add_header", _params, socket) do
    settings = settings(socket.assigns.settings)
    headers = Map.get(settings, "headers", []) ++ [%{"name" => "", "value" => ""}]
    put_settings(socket, Map.put(settings, "headers", headers))
  end

  def handle_event("remove_header", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)
    headers = Map.get(settings, "headers", [])

    case Integer.parse(to_string(row)) do
      {at, ""} when at >= 0 and at < length(headers) ->
        put_settings(socket, put_list(settings, "headers", List.delete_at(headers, at)))

      _ ->
        ignore(socket, "remove_header #{inspect(row)}")
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("RequestEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp field_change(socket, settings, "method", value) when value in @methods,
    do: put_settings(socket, Map.put(settings, "method", value))

  # From Configuration (`ByMatch`): the method left out.
  defp field_change(socket, settings, "method", ""),
    do: put_settings(socket, Map.delete(settings, "method"))

  defp field_change(socket, settings, "url", value),
    do: put_settings(socket, Map.put(settings, "url", String.trim(value)))

  defp field_change(socket, settings, "proxy-user", value) do
    case String.trim(value) do
      "" -> put_settings(socket, Map.delete(settings, "proxy_user_id"))
      id -> put_settings(socket, Map.put(settings, "proxy_user_id", id))
    end
  end

  defp field_change(socket, settings, "success", value) do
    socket = assign(socket, :statuses_text, value)
    put_settings(socket, put_list(settings, "success_statuses", parse_statuses(value)))
  end

  defp field_change(socket, settings, "follow-redirects", value),
    do: put_settings(socket, put_switch(settings, "follow_redirects", value))

  defp field_change(socket, settings, "authorize", value),
    do: put_settings(socket, put_switch(settings, "authorize", value))

  # While a Configuration step may set it, "" leaves it out for one and
  # "tenant" is stored, so the step's own choice wins; otherwise "tenant"
  # (the default) is stored as nothing.
  defp field_change(socket, settings, "trace-context", "") do
    put_settings(socket, Map.delete(settings, "trace_context"))
  end

  defp field_change(socket, settings, "trace-context", "tenant") do
    if ByMatch.configurable?(Request, "trace_context"),
      do: put_settings(socket, Map.put(settings, "trace_context", "tenant")),
      else: put_settings(socket, Map.delete(settings, "trace_context"))
  end

  defp field_change(socket, settings, "trace-context", value)
       when value in @trace_context_values,
       do: put_settings(socket, Map.put(settings, "trace_context", value))

  defp field_change(socket, settings, "send-body", value) do
    if value == "true",
      do:
        put_settings(
          socket,
          Map.put_new(settings, "source", %{
            "in" => LocationPicker.default_body("source", side(settings))
          })
        ),
      else: put_settings(socket, Map.delete(settings, "source"))
  end

  defp field_change(socket, settings, "retry-max", value),
    do: put_retry(socket, settings, "max_attempts", number(value, 1))

  defp field_change(socket, settings, "retry-delay", value),
    do: put_retry(socket, settings, "delay_ms", number(value, 0))

  defp field_change(socket, settings, "retry-backoff", value),
    do: put_retry(socket, settings, "backoff", value)

  # Empty is no time of its own: the attempt may take the step's.
  defp field_change(socket, settings, "retry-attempt-timeout", value) do
    case number(value, nil) do
      nil ->
        put_retry_map(socket, settings, Map.delete(retry(settings), "attempt_timeout_ms"))

      ms ->
        put_retry(socket, settings, "attempt_timeout_ms", ms)
    end
  end

  defp field_change(socket, settings, "retry-on-" <> kind, value) when kind in @retry_on_kinds do
    on = retry(settings)["on"]
    on = if value == "true", do: Enum.uniq(on ++ [kind]), else: List.delete(on, kind)
    # Kept in the order the checkboxes show.
    put_retry(socket, settings, "on", Enum.filter(@retry_on_kinds, &(&1 in on)))
  end

  defp field_change(socket, settings, "header-" <> rest, value) do
    headers = Map.get(settings, "headers", [])

    with [row, part] when part in ["name", "value"] <- String.split(rest, "-", parts: 2),
         {at, ""} when at >= 0 and at < length(headers) <- Integer.parse(row) do
      headers = List.update_at(headers, at, &Map.put(&1, part, value))
      put_settings(socket, Map.put(settings, "headers", headers))
    else
      _ -> ignore(socket, "header-" <> rest)
    end
  end

  defp field_change(socket, _settings, field, _value), do: ignore(socket, field)

  defp ignore(socket, what) do
    Logger.warning("RequestEditor ignored a change of #{what}")
    {:noreply, socket}
  end

  # A whole number is stored as one; anything else as typed, for save to
  # refuse by name. Blank is the default.
  defp number(value, default) do
    trimmed = String.trim(value)

    case Integer.parse(trimmed) do
      {number, ""} -> number
      _ when trimmed == "" -> default
      _ -> trimmed
    end
  end

  defp parse_statuses(text) do
    text |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp put_retry(socket, settings, key, value),
    do: put_retry_map(socket, settings, Map.put(retry(settings), key, value))

  # A step with no retry runs one attempt, as the defaults do, so a retry put
  # back to the defaults is dropped: the draft then matches a step that never
  # had one instead of counting a change.
  # Compared, not matched: a map pattern also matches a map with more keys.
  defp put_retry_map(socket, settings, retry) when retry == @default_retry,
    do: put_settings(socket, Map.delete(settings, "retry"))

  defp put_retry_map(socket, settings, retry),
    do: put_settings(socket, Map.put(settings, "retry", retry))

  defp retry(settings) do
    case Map.get(settings, "retry") do
      %{} = retry -> Map.merge(@default_retry, retry)
      _ -> @default_retry
    end
  end

  defp put_list(settings, key, []), do: Map.delete(settings, key)
  defp put_list(settings, key, list), do: Map.put(settings, key, list)

  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      Editor.notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  # Only the keys the plugin reads, string keys, and the To list always as
  # `targets`: a legacy `target` is its one Body row (`TargetList.rows/2`).
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    settings
    |> Map.take(@keys)
    |> Map.put("targets", TargetList.rows(settings, Request.outputs()))
    |> Map.update("headers", [], fn
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end)
    |> then(fn settings ->
      if settings["headers"] == [], do: Map.delete(settings, "headers"), else: settings
    end)
  end

  defp settings(_settings), do: %{"targets" => []}

  # The step's direction as the pipeline editor hands it in: `answer` for
  # an own Implementation step, whose To rows may write the response.
  defp side(%{"direction" => direction}) when direction in ["response", "answer"],
    do: direction

  defp side(_settings), do: "request"

  # What a Request with no To row does, in every section: it only keeps its
  # outputs for the steps after it (`Plugin.StepOutputs`). Among an
  # Implementation's own steps rows to the response make it the response.
  defp empty_targets_note("answer"),
    do:
      "No target: nothing is written, and the call's body, status and headers are kept " <>
        "for the steps after it to read (Step output). To answer with the call, add rows " <>
        "to Response body, Response status and a Content-Type Response header."

  defp empty_targets_note(_side),
    do:
      "No target: nothing is written, and the call's body, status and headers are kept " <>
        "for the steps after it to read (Step output)."

  # The URL as typed, checked as the plugin checks it: nil while it is
  # still only a scheme.
  defp url_error(url) when url in [nil, "", "http://", "https://"], do: nil

  defp url_error(url) when is_binary(url) do
    cond do
      Request.origin(url) != nil -> nil
      String.contains?(url, ["${", "{{"]) -> @fixed_origin
      true -> "An http:// or https:// URL with a host."
    end
  end

  defp url_error(_url), do: "An http:// or https:// URL with a host."

  # The statuses as typed while they still give the stored list; rebuilt
  # from it otherwise (it was changed elsewhere, or never typed into).
  defp statuses_text(typed, settings) do
    stored = Map.get(settings, "success_statuses", [])

    if is_binary(typed) and parse_statuses(typed) == Enum.map(List.wrap(stored), &text/1),
      do: typed,
      else: stored |> List.wrap() |> Enum.map_join(", ", &text/1)
  end

  defp proxy_user_options(granted, selected) do
    options = Enum.map(granted, &{&1.display_name || &1.id, &1.id})

    if is_binary(selected) and not Enum.any?(granted, &(&1.id == selected)),
      do: options ++ [{"Not granted: #{selected}", selected}],
      else: options
  end

  # An on/off setting: a checkbox posts "true" or "false" and off is stored
  # as nothing; while a Configuration step may set it (`ByMatch`), a select
  # posts "" for From Configuration, and Off is stored so it wins.
  defp put_switch(settings, key, "true"), do: Map.put(settings, key, true)
  defp put_switch(settings, key, ""), do: Map.delete(settings, key)

  defp put_switch(settings, key, _off) do
    if ByMatch.configurable?(Request, key),
      do: Map.put(settings, key, false),
      else: Map.delete(settings, key)
  end

  defp switch_value(settings, key) do
    case Map.get(settings, key) do
      value when value in [true, "true"] -> "true"
      value when value in [false, "false"] -> "false"
      _absent -> ""
    end
  end

  defp trace_context(settings) do
    case Map.get(settings, "trace_context") do
      value when value in @trace_context_values -> value
      _absent -> if ByMatch.configurable?(Request, "trace_context"), do: "", else: "tenant"
    end
  end

  defp trace_contexts(by_match, default) do
    case ByMatch.choice_label(by_match, "trace_context", default, nil,
           labels: trace_labels(default)
         ) do
      nil -> @trace_contexts
      label -> [{label, ""} | @trace_contexts]
    end
  end

  defp trace_title(by_match, default),
    do: ByMatch.title(by_match, "trace_context", default: default, labels: trace_labels(default))

  # A Configuration step's "tenant" reads as the default does, with the
  # tenant's setting it follows.
  defp trace_labels(default),
    do: %{"tenant" => default, "send" => "always", "off" => "never"}

  # The default of Send traceparent, with the tenant's setting it follows.
  defp trace_default(tenant_id) do
    if Settings.get_pipeline_calls_send_traceparent(tenant_id),
      do: "on, as the tenant's setting",
      else: "off, as the tenant's setting"
  end

  defp methods(by_match) do
    case ByMatch.choice_label(by_match, "method", "GET") do
      nil -> @methods
      label -> [{label, ""} | @methods]
    end
  end

  # A header row the proxy replaces when it sends the trace.
  defp trace_header_row?(headers) do
    Enum.any?(headers, fn row ->
      is_binary(row["name"]) and String.downcase(String.trim(row["name"])) in @trace_headers
    end)
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: value
  defp text(value), do: to_string(value)

  @impl true
  def render(assigns) do
    # The From Configuration fields' context (`ByMatch.context/3`).
    assigns =
      assign(
        assigns,
        :by_match,
        ByMatch.context(Request, assigns[:configured], assigns[:settings])
      )

    settings = settings(assigns.settings)
    retry = retry(settings)
    url = Map.get(settings, "url")
    selected = Map.get(settings, "proxy_user_id")
    template_entries = TemplateSuggestions.step_entries(assigns)

    assigns =
      assign(assigns,
        values: settings,
        side: side(settings),
        headers: Map.get(settings, "headers", []),
        url_error: url_error(url),
        send_body?: Map.has_key?(settings, "source"),
        proxy_users: proxy_user_options(assigns.granted_proxy_users, selected),
        selected_user: selected,
        statuses: statuses_text(assigns.statuses_text, settings),
        retry: retry,
        trace_context: trace_context(settings),
        trace_default: trace_default(assigns[:tenant_id]),
        select_class: @select_class,
        backoffs: @backoffs,
        retry_on: @retry_on,
        outputs: Request.outputs(),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        header_names: HeaderSuggestions.names_json(:request),
        template_entries: template_entries,
        template_suggestions: TemplateSuggestions.json([], template_entries),
        input_class: @input_class
      )

    assigns =
      assign(assigns,
        trace_contexts: trace_contexts(assigns.by_match, assigns.trace_default),
        trace_title: trace_title(assigns.by_match, assigns.trace_default)
      )

    ~H"""
    <div id={@id} data-step-editor="request" data-side={@side} class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Calls an HTTP or HTTPS service as a proxy user, through the forward side (its pipelines add the service's credentials), and writes its response body, status or headers where the To rows say. The path, query and header values are templates: <code class="font-mono">{template_example()}</code>. The preview sends nothing until you run the step: Run, on this card, sends the call once and keeps its output for later previews.
        </p>

        <div class="grid grid-cols-1 sm:grid-cols-[auto_minmax(0,1fr)] gap-x-2 gap-y-1 items-end">
          <div>
            <label for={"#{@prefix}-method"} class={label_class()}>Method</label>
            <select
              id={"#{@prefix}-method"}
              name={"#{@prefix}-method"}
              phx-change="change"
              phx-target={@myself}
              class={@select_class}
              title={ByMatch.title(@by_match, "method", default: "GET")}
            >
              {Phoenix.HTML.Form.options_for_select(
                methods(@by_match),
                Map.get(
                  @values,
                  "method",
                  if(ByMatch.configurable?(Request, "method"), do: "", else: "GET")
                )
              )}
            </select>
          </div>
          <div class="min-w-0">
            <label for={"#{@prefix}-url"} class={label_class()}>URL</label>
            <.suggest_input
              id={"#{@prefix}-url"}
              name={"#{@prefix}-url"}
              value={text(@values["url"])}
              mode="template"
              suggestions={@template_suggestions}
              {ByMatch.field(@by_match, "url", example: "https://api.example.com/v2", fallback: "https://api.example.com/v2/items/${var.id}")}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              aria-invalid={@url_error && "true"}
              aria-describedby={@url_error && "#{@prefix}-url-error"}
              class={[@input_class, "font-mono", @url_error && "alternera-input-error"]}
            />
          </div>
        </div>
        <p
          :if={@url_error}
          id={"#{@prefix}-url-error"}
          role="alert"
          class="-mt-2 flex items-start gap-1 text-xs font-medium text-red-700 dark:text-red-300"
        >
          <.icon name="hero-exclamation-circle" class="mt-px h-3.5 w-3.5 shrink-0" />
          {@url_error}
        </p>
        <ByMatch.note
          id={"#{@prefix}-url-by-match"}
          plugin={Request}
          key="url"
          value={@values["url"]}
          class="-mt-2 text-xs text-gray-500 dark:text-gray-300"
        />

        <div id={"#{@prefix}-headers"}>
          <div class="flex items-center justify-between">
            <span class={label_class()}>Headers</span>
            <button
              type="button"
              id={"#{@prefix}-header-add"}
              phx-click="add_header"
              phx-target={@myself}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
            >
              <.icon name="hero-plus" class="w-3 h-3" /> Add header
            </button>
          </div>
          <p
            :if={@headers == [] and not ByMatch.configurable?(Request, "headers")}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            No headers.
          </p>
          <ByMatch.empty_hint
            id={"#{@prefix}-headers-by-match"}
            plugin={Request}
            key="headers"
            value={@headers}
          />
          <div
            :for={{header, row} <- Enum.with_index(@headers)}
            id={"#{@prefix}-header-#{row}"}
            class="mt-1 flex items-center gap-2"
          >
            <.suggest_input
              id={"#{@prefix}-header-#{row}-name"}
              name={"#{@prefix}-header-#{row}-name"}
              value={text(header["name"])}
              suggestions={@header_names}
              placeholder="Name"
              aria-label={"Header #{row + 1} name"}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
              wrapper_class="flex-1 min-w-0"
            />
            <.suggest_input
              id={"#{@prefix}-header-#{row}-value"}
              name={"#{@prefix}-header-#{row}-value"}
              value={text(header["value"])}
              mode="template"
              suggestions={
                TemplateSuggestions.json(
                  HeaderSuggestions.values(:request, text(header["name"])),
                  @template_entries
                )
              }
              placeholder="Value"
              aria-label={"Header #{row + 1} value"}
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "font-mono"]}
              wrapper_class="flex-1 min-w-0"
            />
            <button
              type="button"
              id={"#{@prefix}-header-#{row}-remove"}
              phx-click="remove_header"
              phx-value-row={row}
              phx-target={@myself}
              aria-label={"Remove header #{row + 1}"}
              class="p-1 text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
            >
              <.icon name="hero-trash" class="h-3 w-3" />
            </button>
          </div>
        </div>

        <div class="space-y-2">
          <.check
            id={"#{@prefix}-send-body"}
            label="Send a body"
            checked={@send_body?}
            target={@myself}
          />
          <LocationPicker.grid :if={@send_body?} id={"#{@prefix}-locations"}>
            <LocationPicker.picker
              prefix={@prefix}
              role="source"
              label="From"
              error={LocationPicker.error_for(@errors, "source", @setting_errors, ["source"])}
              side={@side}
              settings={@values}
              hints={@location_hints}
              target={@myself}
              input_class={@input_class}
              steps_before={@steps_before}
            />
          </LocationPicker.grid>
        </div>

        <TargetList.list
          prefix={@prefix}
          rows={@values["targets"]}
          outputs={@outputs}
          side={@side}
          errors={@errors}
          setting_errors={@setting_errors}
          hints={@location_hints}
          key_suggestions={TargetList.key_suggestions(@played_header_names, @name_hints || %{})}
          target={@myself}
          input_class={@input_class}
          select_class={@select_class}
          empty_note={empty_targets_note(@side)}
        />

        <div>
          <label for={"#{@prefix}-proxy-user"} class={label_class()}>Proxy user</label>
          <select
            id={"#{@prefix}-proxy-user"}
            name={"#{@prefix}-proxy-user"}
            phx-change="change"
            phx-target={@myself}
            class={[@select_class, "w-full"]}
          >
            <option value="">Choose a proxy user...</option>
            {Phoenix.HTML.Form.options_for_select(@proxy_users, @selected_user)}
          </select>
          <p
            :if={@granted_proxy_users == []}
            id={"#{@prefix}-no-proxy-users"}
            role="note"
            class="mt-1 text-xs text-amber-700 dark:text-amber-300"
          >
            No proxy user may be acted as yet: a tenant admin grants "Pipelines may act as this user" on a proxy user (Tenant → Proxy users).
          </p>
        </div>

        <div>
          <label for={"#{@prefix}-success"} class={label_class()}>Success statuses</label>
          <div class="flex items-center gap-3">
            <.suggest_input
              id={"#{@prefix}-success"}
              name={"#{@prefix}-success"}
              value={@statuses}
              mode="list"
              suggestions={StatusSuggestions.with_classes()}
              {ByMatch.field(@by_match, "success_statuses", default: "2xx")}
              spellcheck="false"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              class={[@input_class, "w-full font-mono"]}
              wrapper_class="flex-1 min-w-0"
            />
            <.switch_choice
              id={"#{@prefix}-follow-redirects"}
              label="Follow redirects"
              by_match={ByMatch.choice_label(@by_match, "follow_redirects", "off")}
              by_match_title={ByMatch.title(@by_match, "follow_redirects", default: "off")}
              value={switch_value(@values, "follow_redirects")}
              select_class={@select_class}
              target={@myself}
            />
          </div>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Comma-separated: 2xx, 201 or 200-204. Any other status fails the step with http_status. Redirects followed: at most 5, to the same origin.
          </p>
        </div>

        <div>
          <.switch_choice
            id={"#{@prefix}-authorize"}
            label="Authorize with the auth profile for this URL"
            by_match={ByMatch.choice_label(@by_match, "authorize", "off")}
            by_match_title={ByMatch.title(@by_match, "authorize", default: "off")}
            value={switch_value(@values, "authorize")}
            select_class={@select_class}
            target={@myself}
          />
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            The token of the auth profile a replay to this URL uses goes in the Authorization header. A 401 gets one more call with a new token. No profile or no token fails the step with auth_failed.
          </p>
        </div>

        <div>
          <label for={"#{@prefix}-trace-context"} class={label_class()}>Send traceparent</label>
          <select
            id={"#{@prefix}-trace-context"}
            name={"#{@prefix}-trace-context"}
            phx-change="change"
            phx-target={@myself}
            class={[@select_class, "w-full"]}
            title={@trace_title}
          >
            {Phoenix.HTML.Form.options_for_select(@trace_contexts, @trace_context)}
          </select>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            The called service gets the exchange's trace, so its logs match the proxy's recordings.
          </p>
          <p
            :if={@trace_context != "off" and trace_header_row?(@headers)}
            id={"#{@prefix}-trace-context-header-note"}
            role="note"
            class="mt-1 text-xs text-gray-600 dark:text-gray-300"
          >
            {if @trace_context in ["tenant", ""],
              do:
                "When the tenant sends it, the proxy replaces this step's traceparent and tracestate headers.",
              else:
                "The proxy replaces this step's traceparent and tracestate headers when it sends the trace."}
          </p>
        </div>

        <StepFields.disclosure id={"#{@prefix}-retry"} label="Retry">
          <div class="grid grid-cols-1 sm:grid-cols-4 items-end gap-x-3 gap-y-2">
            <div>
              <label for={"#{@prefix}-retry-max"} class={label_class()}>Max attempts</label>
              <input
                type="number"
                id={"#{@prefix}-retry-max"}
                name={"#{@prefix}-retry-max"}
                value={text(@retry["max_attempts"])}
                min="1"
                max="5"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                class={@input_class}
              />
            </div>
            <div>
              <label for={"#{@prefix}-retry-delay"} class={label_class()}>Delay (ms)</label>
              <input
                type="number"
                id={"#{@prefix}-retry-delay"}
                name={"#{@prefix}-retry-delay"}
                value={text(@retry["delay_ms"])}
                min="0"
                max="10000"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                class={@input_class}
              />
            </div>
            <div>
              <label for={"#{@prefix}-retry-backoff"} class={label_class()}>Backoff</label>
              <select
                id={"#{@prefix}-retry-backoff"}
                name={"#{@prefix}-retry-backoff"}
                phx-change="change"
                phx-target={@myself}
                class={[@select_class, "w-full"]}
              >
                {Phoenix.HTML.Form.options_for_select(@backoffs, @retry["backoff"])}
              </select>
            </div>
            <div>
              <label for={"#{@prefix}-retry-attempt-timeout"} class={label_class()}>
                Attempt timeout (ms)
              </label>
              <input
                type="number"
                id={"#{@prefix}-retry-attempt-timeout"}
                name={"#{@prefix}-retry-attempt-timeout"}
                value={text(@retry["attempt_timeout_ms"])}
                min="1"
                max="600000"
                placeholder="The step's"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                class={@input_class}
              />
            </div>
          </div>
          <div id={"#{@prefix}-retry-on"} class="mt-2">
            <span class={label_class()}>Retry on</span>
            <div class="mt-1 flex flex-wrap gap-x-4 gap-y-1">
              <.check
                :for={{kind, label} <- @retry_on}
                id={"#{@prefix}-retry-on-#{kind}"}
                label={label}
                checked={kind in List.wrap(@retry["on"])}
                target={@myself}
              />
            </div>
          </div>
          <p class="mt-2 text-xs text-gray-500 dark:text-gray-300">
            Every attempt and delay counts against the step's timeout (Advanced). An attempt
            timeout cuts off a call the service holds, leaving time for the next attempt.
          </p>
        </StepFields.disclosure>
      </div>
    </div>
    """
  end

  defp template_example, do: "${var.name}"

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :by_match, :string, default: nil, doc: "the From Configuration choice; nil for a checkbox"
  attr :by_match_title, :string, default: nil, doc: "its hover (`ByMatch.title/3`)"
  attr :value, :string, required: true, doc: "\"true\", \"false\" or \"\" (left out)"
  attr :select_class, :any, required: true
  attr :target, :any, required: true

  # An on/off setting: a checkbox, or, while a Configuration step may set
  # it, a select whose first choice leaves it out (`ByMatch`).
  defp switch_choice(%{by_match: nil} = assigns) do
    ~H"""
    <.check id={@id} label={@label} checked={@value == "true"} target={@target} />
    """
  end

  defp switch_choice(assigns) do
    ~H"""
    <label for={@id} class="inline-flex items-center gap-1.5 text-sm text-gray-700 dark:text-gray-200">
      {@label}
      <select
        id={@id}
        name={@id}
        phx-change="change"
        phx-target={@target}
        class={@select_class}
        title={@by_match_title}
      >
        {Phoenix.HTML.Form.options_for_select(
          [{@by_match, ""}, {"On", "true"}, {"Off", "false"}],
          @value
        )}
      </select>
    </label>
    """
  end

  # A checkbox the change handler reads by name: the hidden `false` goes
  # first so an unchecked box still sends its name.
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :checked, :boolean, default: false
  attr :target, :any, required: true

  defp check(assigns) do
    ~H"""
    <label for={@id} class="inline-flex items-center gap-1.5 text-sm text-gray-700 dark:text-gray-200">
      <input type="hidden" name={@id} value="false" />
      <input
        type="checkbox"
        id={@id}
        name={@id}
        value="true"
        checked={@checked}
        phx-change="change"
        phx-target={@target}
        class="alternera-check"
      />
      {@label}
    </label>
    """
  end

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"
end
