defmodule AlterneraProxy.PluginHosts.StepEditor do
  @moduledoc """
  The editor of a plugin host step (`PluginHosts.Step`): `Plugins.Camel.Editor`
  and `Plugins.Command.Editor` are LiveComponents that hand `update/3`,
  `handle_event/4` and `render/2` here with their `t:t/0`, which names the
  step (`PluginHosts.Step`) and its wording. It is mounted by the pipeline
  editor once per step.

  **Host** (`<prefix>-host`): a select of the kind's plugin hosts the tenant
  may call (`PluginHosts.names_for/2`). Hosts are the installation's,
  configured in the application environment of the kind's plugin
  (`c:PluginHosts.Kind.hosts_app/0`, `hosts`); with
  none configured a callout says so (`<prefix>-no-hosts`). A stored host
  the list does not have (not configured, or not open to this tenant) is
  shown as its name with a note (`<prefix>-host-unknown`); the step fails
  `unavailable` when it runs. For a host on the list, under the select:
  its protocol (`<prefix>-protocol`, `PluginHosts.describe/2`), a pill
  saying whether its calls are recorded (`<prefix>-recording`, in words,
  so colour is not the only signal) and what that means
  (`<prefix>-recording-note`): over HTTP each call is an exchange of its
  own; over the port there is no exchange, and only playing the step in
  the preview saves the input and the answer (the step's `record`).

  **Operation** (`<prefix>-operation`, labelled with the step's `op_label`,
  "Route" for Camel; the setting is its `op_key`): when the chosen host is
  running, a select of the operations its catalogue lists
  (`PluginHosts.catalogue/3`), the chosen one's description under it
  (`<prefix>-operation-description`); a stored operation the catalogue
  does not list is kept and marked (`<prefix>-operation-unknown`). When
  the host is not running, a text field and a note that the list is not
  available (`<prefix>-operation-offline`). The catalogue is a call to
  the host's pool, so it is read in `update/2` and after a change, only
  when the host differs from the one last read.

  **Written here** (a step with `definitions?`, Camel): when the chosen host
  takes written routes (`PluginHosts.written_routes?/3`), or the step holds
  a document, a segmented control under the host (`<prefix>-route-source`,
  buttons `<prefix>-route-source-host` and `<prefix>-route-source-written`)
  says where the operation is. Written here puts a starter document in
  `definition` (and `main` as the operation when none is named) and shows
  it in a YAML editor: the proxy's `YamlText` hook (CodeMirror in the
  `lua_editor.js` bundle, language `camel_yaml`), written out here as the
  proxy's `yaml_text_editor` writes it, since a package cannot call that
  component. Its element is `<prefix>-definition` (`phx-update="ignore"`,
  the stand-in textarea `<prefix>-definition-source`), its events
  `"written_routes_open"` (answered with `"written_routes:set"`, the
  stored text) and `"written_routes_change"` {text}, stored as typed; a
  document the pipeline editor replaces goes to it as `"written_routes:set"`.
  The save error is `<prefix>-definition-error`, which the hook puts on
  the editor as `aria-invalid` and `aria-describedby`. The operation is
  then a text field, the entry (`<prefix>-operation`, a `suggest_input`
  offering the document's routes as the last check read them, noted by
  `<prefix>-operation-entry-note`), and nothing of the host's catalogue
  shows: no select, description, unknown or offline note. On the host
  drops `definition` and keeps the operation.

  **Check** (written here): the host checks the document without running
  it (`PluginHosts.Step.check/3`, off the LiveView with `start_async`)
  when the editor opens, and again whenever the document, the host, the
  entry, the input rows' names and destinations or Send a body change;
  read-only editors check too, as they only show. The findings the host
  places on a line go to the editor as `"written_routes:diagnostics"`;
  `<prefix>-definition-check` (`data-outcome` `checking`, `ok`,
  `problems` or `unavailable`) says how it went, errors and warnings
  counted in words, and `<prefix>-definition-findings` lists the host's
  findings, each with its word and line. What the entry route reads feeds
  the listed inputs below, as a host route's catalogue entry does, so
  those findings are not repeated in the list. A host that takes no
  written routes or is not the tenant's shows no status. A document on a host that takes none is kept,
  with a warning (`<prefix>-definition-unavailable`). Try calls the
  written entry, and an error the host places in the document shows its
  line and column (`<prefix>-try-result-where`).

  **Completion** (written here): once the editor has opened, and when the
  host changes, the host's vocabulary (`PluginHosts.vocabulary/4`, off the
  LiveView) goes to the editor as `"written_routes:schema"`, with the
  tenant's variable and secret names (`variables`, names only) and the
  input rows (`inputs`, `{name, as}`); a change of the rows alone goes as
  `"written_routes:schema"` with `merge: true` and only `inputs`, and each
  check's routes go the same way as `routes`. A fetch
  first empties the schema (`%{}`), so a host that takes no written routes
  or cannot answer (logged) leaves the editor without completion rather
  than with the last host's. The databases behind the host's listed data
  sources are read when the editor asks, `"written_routes_describe"`
  `%{"bean"}` (the names of its tables, views and procedures) or with
  `"table"` / `"procedure"` `%{"schema", "name"}` (one's columns or
  parameters), each once per vocabulary (`PluginHosts.describe/6`, off the
  LiveView); the answer goes as `"written_routes:schema"` with `at`, the
  path in the schema to put `value` at (`["databases", bean, "names"]`,
  `[…, "columns" | "parameters", "<schema>.<name>"]`), and a failure
  (logged) as `%{"error" => message, "retry" => boolean}` there: one
  that may pass (a host not ready, a database busy, slow or unreachable)
  may be asked again after 10 s, any other never in
  this vocabulary.

  **Reload** (`<prefix>-reload`), beside the operation's label when the
  host is running and its entry allows it (`PluginHosts.reloadable?/3`)
  but does not reload on its own; one that does (`PluginHosts.auto_reload?/3`)
  shows **Auto reload is on** (`<prefix>-auto-reload`) instead, and the
  editor reads its catalogue again on every update and event and when the
  operation's select gets focus (`refresh_catalogue`). Reload
  has the host read its operations again (`PluginHosts.reload/3`) off the
  LiveView (`start_async`; the plugin's editor hands `handle_async/4`
  here), then lists the operations it got back. `<prefix>-reload-status`
  says how many it serves, or why it kept the old ones.

  **Listed inputs** (`<prefix>-listed`): when the chosen operation's
  catalogue entry has `inputs` (each a `name`, an `as`, optionally
  `required` and `description`; a Camel host reads them from the route,
  `"inputs_from": "expressions"`), they are listed under it, leaving out
  what the step cannot send (a name it refuses; without destinations,
  anything but a field). Each item (`<prefix>-listed-<i>`, its
  `data-status` `sent`, `body`, `elsewhere` or `missing`) has an Add
  button when missing (`<prefix>-listed-<i>-add`), which appends a row with
  an empty value and, with destinations, its `as`; **Add the n missing**
  (`<prefix>-listed-add-all`) shows with two or more. A row whose name the
  list does not have, or has going elsewhere, is noted
  (`<prefix>-input-<n>-listed`), the latter with a button that moves it
  (`<prefix>-input-<n>-listed-fix`). The list is advice; save does not
  read it.

  **Inputs** (`inputs`): free rows, each a name
  (`<prefix>-input-<n>-name`, checked with `Plugin.Input.name?/1`, a bad one
  marked `<prefix>-input-<n>-name-error` but stored: save refuses it) and a
  value template (`<prefix>-input-<n>-value`), with **Leave out when
  empty** (`<prefix>-input-<n>-omit`) and a remove button
  (`<prefix>-input-<n>-remove`); **Add input** is `<prefix>-input-add`. A
  row stored with `from` (a place, set through the API) shows that place
  as the value's placeholder and is kept until a value replaces it. For a
  step with destinations (`input_destinations?`, Camel), each row has a
  segmented control of where it goes (`<prefix>-input-<n>-as`, one button
  `<prefix>-input-<n>-as-<field|header|property>`, stored as the row's
  `as`), the default one marked when none is stored; with a body Field is
  not offered, and ticking Send a body turns a stored Field into the
  default, a header.

  **Send a body** (`<prefix>-send-body`): ticked, the call carries a body
  read from `source`, stored explicitly (ticking stores the side's whole
  body, `LocationPicker.default_body/2`); unticked, `source` and
  `content_type` go. While ticked, the `LocationPicker` of role `source`
  (`<prefix>-loc-source-…`, in `<prefix>-locations`) and **Content type**
  (`<prefix>-content-type`, `content_type`, dropped when empty), each with
  its save error under it (`<prefix>-loc-source-error`,
  `<prefix>-content-type-error`), and a note (`<prefix>-body-note`), a
  warning callout when the chosen host does not serve HTTP
  (`PluginHosts.http?/3`), so its call fails.

  **To** (`targets`), the `TargetList` of the step's one output, `body`
  (the operation's answer, `PluginHosts.Step.outputs/0`), as a Call step's.

  **Try** (`<prefix>-try`, opened by `<prefix>-try-toggle`), when the
  host is open to the tenant and lists the chosen operation: a sample per
  named input row (`<prefix>-try-<n>`, the row's value when it holds no
  template), a sample body (`<prefix>-try-body`) when the step sends one,
  and Call (`<prefix>-try-run`), one real call off the LiveView
  (`PluginHosts.Step.try_call/5`). `<prefix>-try-result` (`data-outcome`
  `ok` or `error`) shows the body, the headers and the trace, or the
  error, where it failed and the trace.

  Every change keeps the settings it does not touch.

  Assigns from the pipeline editor: `id`, `prefix`, `node_key`,
  `settings` (with the step's side in `direction`), `errors`,
  `read_only`, `tenant_id`, `json_paths`, `name_hints`, `steps_before`
  and `notify`. The
  settings go to the pipeline editor with
  `Plugin.Editor.notify_step_settings_changed/2`.
  """
  use Phoenix.Component

  import AlterneraProxy.Plugin.Editor
  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]
  # How long a describe that failed in a way that may pass waits before
  # the editor may ask again.
  @describe_retry_ms 10_000

  require Logger
  require Phoenix.LiveView

  alias AlterneraProxy.Plugin.Editor.CappedText
  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugin.Input
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Secret
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.Step

  @enforce_keys [:step, :intro, :op_label, :op_choose, :op_placeholder]
  defstruct @enforce_keys

  @typedoc """
  A plugin's editor: `step`, its `PluginHosts.Step`; `intro`, the sentence
  under the Configuration toggle; `op_label`, the operation field's label
  ("Route"); `op_choose`, its select's empty choice ("Choose a route...");
  `op_placeholder`, its text field's placeholder when the host is not
  running.
  """
  @type t :: %__MODULE__{
          step: Step.t(),
          intro: String.t(),
          op_label: String.t(),
          op_choose: String.t(),
          op_placeholder: String.t()
        }

  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-sm"

  # What Written here starts from: one route, its entry `direct:main`.
  @starter_definition """
  - route:
      from:
        uri: direct:main
        steps:
          - setBody:
              simple: "Hello ${body[name]}"
  """

  @doc "The LiveComponent's `update/2`."
  def update(%__MODULE__{} = editor, assigns, socket) do
    previous = Map.has_key?(assigns, :settings) && socket.assigns[:settings]

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:tenant_id, fn -> nil end)
      |> assign_new(:json_paths, fn -> %{} end)
      |> assign_new(:name_hints, fn -> %{} end)
      |> assign_new(:catalogue, fn -> nil end)
      |> assign_new(:steps_before, fn -> [] end)
      |> assign_new(:editing_in, fn -> nil end)
      |> assign_new(:reload, fn -> nil end)
      |> assign_new(:try_open, fn -> false end)
      |> assign_new(:try_samples, fn -> %{} end)
      |> assign_new(:try_body, fn -> "" end)
      |> assign_new(:try_result, fn -> nil end)
      |> assign_new(:check, fn -> nil end)
      |> assign_new(:checking?, fn -> false end)
      |> assign_new(:checked_for, fn -> nil end)
      |> assign_new(:sent_definitions, fn -> [] end)
      |> assign_new(:vocabulary_for, fn -> nil end)
      |> assign_new(:vocabulary_open?, fn -> false end)
      |> assign_new(:schema_inputs, fn -> nil end)
      |> assign_new(:described, fn -> %{} end)
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])
      |> assign(:editor, editor)
      |> assign_new(:editor_src, fn ->
        Phoenix.VerifiedRoutes.static_path(socket, "/assets/js/lua_editor.js")
      end)

    kind = editor.step.plugin

    {:ok,
     socket
     |> assign(:hosts, PluginHosts.names_for(kind, socket.assigns.tenant_id))
     |> assign(:configured?, PluginHosts.hosts(kind) != [])
     |> assign_catalogue()
     |> push_replaced_definition(previous)
     |> start_check()
     |> start_vocabulary()
     |> push_schema_inputs()}
  end

  # A document the pipeline editor replaced (an undo, another member of
  # the draft) goes to the YAML editor, whose element the page does not
  # patch. The editor's own change comes back as the text it holds.
  defp push_replaced_definition(socket, previous) when previous in [nil, false], do: socket

  #
  # The texts the editor sent and the page has not yet given back wait in
  # `sent_definitions`, oldest first: settings that bring one back are the
  # page catching up (the editor may already hold newer text), so nothing
  # is pushed and the queue drops it and what came before it.
  defp push_replaced_definition(socket, previous) do
    sent = socket.assigns.sent_definitions

    case Map.get(settings(socket.assigns.settings), "definition") do
      text when is_binary(text) ->
        cond do
          text in sent ->
            assign(
              socket,
              :sent_definitions,
              Enum.drop(sent, Enum.find_index(sent, &(&1 == text)) + 1)
            )

          text != Map.get(settings(previous), "definition") ->
            socket |> assign(:sent_definitions, []) |> push_definition(text)

          true ->
            socket
        end

      _other ->
        socket
    end
  end

  defp push_definition(socket, text),
    do:
      Phoenix.LiveView.push_event(socket, "written_routes:set", %{
        id: "#{socket.assigns.prefix}-definition",
        text: text
      })

  # Has the host check the written document (`Step.check/3`) when what
  # the check reads changed since the last one, or with `force`; a step
  # not written here forgets the last check. A result is kept only when it
  # is for what was asked last (`handle_async/4`).
  defp start_check(socket, force? \\ false) do
    step = socket.assigns.editor.step
    settings = settings(socket.assigns.settings)

    cond do
      not written?(step, settings) ->
        assign(socket, check: nil, checking?: false, checked_for: nil)

      not Phoenix.LiveView.connected?(socket) ->
        socket

      true ->
        key = check_key(step, settings)

        if force? or key != socket.assigns.checked_for do
          tenant = socket.assigns.tenant_id

          socket
          |> assign(checking?: true, checked_for: key)
          |> Phoenix.LiveView.start_async(:check, fn ->
            {key, Step.check(step, settings, tenant)}
          end)
        else
          socket
        end
    end
  end

  # What the YAML editor completes (`PluginHosts.vocabulary/4`, with the
  # tenant's variable and secret names, `Plugin.Secret.names/1`), read off
  # the LiveView once the editor has opened (`force`: a hook that mounted
  # again has none; before it mounts nothing hears the push) and again when
  # the host changes, and pushed as its schema by `handle_async/4`. A
  # host with no written routes, or none, empties the schema, so the last
  # host's components and beans are not offered for another; so does a
  # host that cannot answer, and the next open asks again.
  defp start_vocabulary(socket, force? \\ false) do
    step = socket.assigns.editor.step
    settings = settings(socket.assigns.settings)
    host = host(settings)

    cond do
      not socket.assigns.vocabulary_open? or not Phoenix.LiveView.connected?(socket) ->
        socket

      not written?(step, settings) or not is_binary(host) or
          not PluginHosts.written_routes?(step.plugin, host, socket.assigns.tenant_id) ->
        if socket.assigns.vocabulary_for == nil,
          do: socket,
          else: socket |> assign(:vocabulary_for, nil) |> push_schema(%{})

      force? or host != socket.assigns.vocabulary_for ->
        tenant = socket.assigns.tenant_id

        socket
        |> assign(vocabulary_for: host, described: %{})
        |> push_schema(%{})
        |> Phoenix.LiveView.start_async(:vocabulary, fn ->
          {host, PluginHosts.vocabulary(step.plugin, host, tenant), Secret.names(tenant)}
        end)

      true ->
        socket
    end
  end

  defp push_schema(socket, schema),
    do:
      Phoenix.LiveView.push_event(socket, "written_routes:schema", %{
        id: "#{socket.assigns.prefix}-definition",
        schema: schema
      })

  # Whether a describe may be started: never asked, or failed in a way
  # that may pass and due again (`describe_failed/4`).
  defp describe_due?(:never), do: true
  defp describe_due?(retry_at) when is_integer(retry_at), do: now_ms() >= retry_at
  defp describe_due?(:asked), do: false

  # One answer about a database, put at `at` in the editor's schema.
  defp push_schema_at(socket, at, value),
    do:
      Phoenix.LiveView.push_event(socket, "written_routes:schema", %{
        id: "#{socket.assigns.prefix}-definition",
        at: at,
        value: value
      })

  # What the editor asks about a database, as `{kind, schema, name}`, or
  # nil for a request it cannot be.
  defp describe_request(%{"table" => %{"name" => name} = table}) when is_binary(name),
    do: {"table", text_or_nil(table["schema"]), name}

  defp describe_request(%{"procedure" => %{"name" => name} = procedure}) when is_binary(name),
    do: {"procedure", text_or_nil(procedure["schema"]), name}

  defp describe_request(%{} = params)
       when not is_map_key(params, "table") and
              not is_map_key(params, "procedure"),
       do: {"names", nil, nil}

  defp describe_request(_params), do: nil

  defp text_or_nil(value) when is_binary(value) and value != "", do: value
  defp text_or_nil(_value), do: nil

  defp describe_at(bean, {"names", _schema, _name}), do: ["databases", bean, "names"]

  defp describe_at(bean, {kind, schema, name}) do
    group = if kind == "table", do: "columns", else: "parameters"
    ["databases", bean, group, if(schema, do: "#{schema}.#{name}", else: name)]
  end

  # What goes at the path: the names as the host answers them, a table's
  # columns and a procedure's parameters as their lists.
  defp describe_value({"table", _schema, _name}, %{"columns" => columns}), do: columns
  defp describe_value({"procedure", _schema, _name}, %{"parameters" => list}), do: list
  defp describe_value(_request, answer), do: answer

  defp describe_object({"names", _schema, _name}), do: %{}

  defp describe_object({kind, schema, name}),
    do: %{kind => if(schema, do: %{"schema" => schema, "name" => name}, else: %{"name" => name})}

  # The routes the last check read in the document, merged into the
  # editor's schema as `routes`: `direct:` completes them, as the entry
  # field does, beside what the editor reads from the text itself.
  defp push_check_routes(socket, {:ok, %{routes: routes}}) when is_list(routes),
    do:
      Phoenix.LiveView.push_event(socket, "written_routes:schema", %{
        id: "#{socket.assigns.prefix}-definition",
        schema: %{"routes" => routes},
        merge: true
      })

  defp push_check_routes(socket, _check), do: socket

  # The input rows, as the schema's `inputs` (`${header.<name>}` and the
  # like complete them): sent with the vocabulary, and on their own,
  # merged into the schema the editor holds, when they change.
  defp schema_inputs(settings) do
    source? = Map.has_key?(settings, "source")

    for row <- inputs(settings), name = Map.get(row, "name"), is_binary(name), name != "" do
      %{"name" => name, "as" => row_as(Map.get(row, "as"), source?)}
    end
  end

  defp push_schema_inputs(socket) do
    inputs = schema_inputs(settings(socket.assigns.settings))

    if socket.assigns.schema_inputs in [nil, inputs] do
      socket
    else
      socket
      |> assign(:schema_inputs, inputs)
      |> Phoenix.LiveView.push_event("written_routes:schema", %{
        id: "#{socket.assigns.prefix}-definition",
        schema: %{"inputs" => inputs},
        merge: true
      })
    end
  end

  # What a check reads: the host, the document, the entry and, for the
  # entry's inputs against the rows, each row's name and destination.
  defp check_key(step, settings) do
    source? = Map.has_key?(settings, "source")
    rows = Enum.map(inputs(settings), &{Map.get(&1, "name"), row_as(Map.get(&1, "as"), source?)})
    {host(settings), Map.get(settings, "definition"), text(settings, step.op_key), rows}
  end

  defp written?(step, settings), do: step.definitions? and Map.has_key?(settings, "definition")

  # The chosen host's catalogue, `{host, result}`: read again only when
  # the host changed, or every time for a host that reloads on its own
  # (`PluginHosts.auto_reload?/3`), whose routes may have changed since.
  defp assign_catalogue(socket) do
    host = host(settings(socket.assigns.settings))
    kind = socket.assigns.editor.step.plugin
    tenant_id = socket.assigns.tenant_id

    case socket.assigns.catalogue do
      {^host, _result} = cached ->
        if is_binary(host) and PluginHosts.auto_reload?(kind, host, tenant_id),
          do:
            assign(socket, :catalogue, {host, catalogue(socket.assigns.editor, host, tenant_id)}),
          else: assign(socket, :catalogue, cached)

      _other ->
        assign(socket, :catalogue, {host, catalogue(socket.assigns.editor, host, tenant_id)})
    end
  end

  defp catalogue(_editor, nil, _tenant_id), do: {:error, :no_host}

  defp catalogue(editor, host, tenant_id) do
    case PluginHosts.catalogue(editor.step.plugin, host, tenant_id) do
      {:ok, ops} when is_list(ops) ->
        {:ok, for(%{"name" => name} = op <- ops, is_binary(name), do: op)}

      {:error, reason} = error ->
        Logger.info(
          "#{editor.step.name} editor: no catalogue of plugin host #{host}: #{inspect(reason)}"
        )

        error
    end
  end

  @doc "The LiveComponent's `handle_async/3`: a Reload's, a Try's or a check's result."
  def handle_async(%__MODULE__{} = editor, :reload, result, socket) do
    host = host(settings(socket.assigns.settings))

    case result do
      {:ok, {:ok, ops}} ->
        ops = for %{"name" => name} = op <- ops, is_binary(name), do: op

        {:noreply,
         socket |> assign(:catalogue, {host, {:ok, ops}}) |> assign(:reload, {:ok, length(ops)})}

      {:ok, {:error, reason}} ->
        {:noreply, assign(socket, :reload, {:error, reload_message(reason, editor.step.op_noun)})}

      {:exit, reason} ->
        Logger.error("#{editor.step.name} editor: reload of #{host} crashed: #{inspect(reason)}")
        {:noreply, assign(socket, :reload, {:error, "The reload stopped: #{inspect(reason)}"})}
    end
  end

  def handle_async(%__MODULE__{} = editor, :try, result, socket) do
    case result do
      {:ok, outcome} ->
        {:noreply, assign(socket, :try_result, outcome)}

      {:exit, reason} ->
        Logger.error("#{editor.step.name} editor: try crashed: #{inspect(reason)}")

        {:noreply,
         assign(
           socket,
           :try_result,
           {:error, %{"type" => "crashed", "message" => inspect(reason)}}
         )}
    end
  end

  def handle_async(%__MODULE__{} = editor, :vocabulary, result, socket) do
    case result do
      {:ok, {host, {:ok, vocabulary}, names}} when host == socket.assigns.vocabulary_for ->
        inputs = schema_inputs(settings(socket.assigns.settings))

        schema =
          vocabulary
          |> Map.put("variables", names)
          |> Map.put("inputs", inputs)
          |> Map.put("routes", entry_routes(socket.assigns.check))

        {:noreply, socket |> assign(:schema_inputs, inputs) |> push_schema(schema)}

      {:ok, {host, {:error, reason}, _names}} ->
        Logger.warning(
          "#{editor.step.name} editor: no completion for host #{host}: #{inspect(reason)}"
        )

        # The schema was emptied when the fetch began. The host stays
        # `vocabulary_for`, so an edit does not ask a host that is down
        # again; the next open does.
        {:noreply, socket}

      {:ok, _stale} ->
        {:noreply, socket}

      {:exit, reason} ->
        Logger.error("#{editor.step.name} editor: the vocabulary crashed: #{inspect(reason)}")
        {:noreply, socket}
    end
  end

  def handle_async(%__MODULE__{} = editor, {:describe, host, bean, request}, result, socket) do
    at = describe_at(bean, request)

    case result do
      # For a host the step no longer names.
      _stale when host != socket.assigns.vocabulary_for ->
        {:noreply, socket}

      {:ok, {:ok, answer}} ->
        {:noreply, push_schema_at(socket, at, describe_value(request, answer))}

      {:ok, {:error, reason}} ->
        Logger.warning(
          "#{editor.step.name} editor: could not describe ##{bean} on host #{host}: #{inspect(reason)}"
        )

        {:noreply, describe_failed(socket, {host, bean, request}, at, reason)}

      {:exit, reason} ->
        Logger.error(
          "#{editor.step.name} editor: describing ##{bean} crashed: #{inspect(reason)}"
        )

        {:noreply, describe_failed(socket, {host, bean, request}, at, {:exit, reason})}
    end
  end

  def handle_async(%__MODULE__{} = editor, :check, result, socket) do
    case result do
      {:ok, {key, outcome}} when key == socket.assigns.checked_for ->
        {:noreply, socket |> assign(checking?: false) |> put_check(outcome)}

      {:ok, {_key, _outcome}} ->
        {:noreply, socket}

      {:exit, reason} ->
        Logger.error("#{editor.step.name} editor: the check crashed: #{inspect(reason)}")

        {:noreply,
         socket |> assign(checking?: false) |> put_check({:error, "The check stopped."})}
    end
  end

  # A failed describe, where its answer would go; one that may pass is
  # let through again after @describe_retry_ms.
  defp describe_failed(socket, key, at, reason) do
    retry? = describe_retry?(reason)

    described =
      if retry?,
        do: Map.put(socket.assigns.described, key, now_ms() + @describe_retry_ms),
        else: socket.assigns.described

    socket
    |> assign(:described, described)
    |> push_schema_at(at, %{"error" => describe_message(reason), "retry" => retry?})
  end

  defp describe_retry?({:op_failed, _type, _message, %{"retry" => retry}}), do: retry == true
  defp describe_retry?({:op_failed, _type, _message, _details}), do: false
  defp describe_retry?({:exit, _reason}), do: true

  defp describe_retry?(reason),
    do: reason in [:not_ready, :not_found, :host_down, :host_gone, :timeout, :unavailable]

  defp now_ms, do: System.monotonic_time(:millisecond)

  # A check's outcome, and the marks of the findings the host placed on a
  # line in the YAML editor.
  defp put_check(socket, outcome) do
    check = if outcome == :none, do: nil, else: outcome

    diagnostics =
      case check do
        {:ok, %{diagnostics: diagnostics}} ->
          for %{kind: :routes, line: line} = d <- diagnostics, is_integer(line) do
            %{line: line, severity: to_string(d.severity), message: d.message}
          end

        _other ->
          []
      end

    socket
    |> assign(:check, check)
    |> Phoenix.LiveView.push_event("written_routes:diagnostics", %{
      id: "#{socket.assigns.prefix}-definition",
      diagnostics: diagnostics
    })
    |> push_check_routes(check)
  end

  defp describe_message({:op_failed, _type, message, _details}) when is_binary(message),
    do: message

  defp describe_message(:not_ready), do: "The host is not ready."
  defp describe_message(:host_unavailable), do: "The host could not start."
  defp describe_message(reason), do: "The host could not describe it: #{inspect(reason)}"

  defp reload_message({:reload_failed, message}, _noun), do: message

  defp reload_message(:not_reloadable, _noun),
    do: "This host's configuration does not allow a reload from the editor."

  defp reload_message(:not_running, noun),
    do: "The host is not running now: it reads its #{noun}s when it next starts."

  defp reload_message(reason, noun)
       when reason in [:host_starting, :host_restarting, :no_ready_host],
       do: "The host is not ready: its #{noun}s were not reloaded. Try again in a moment."

  defp reload_message(reason, _noun), do: "The reload failed: #{inspect(reason)}"

  @doc "The LiveComponent's `handle_event/3`."
  def handle_event(%__MODULE__{} = editor, event, params, socket),
    do: event(event, params, socket |> assign(:editor, editor) |> assign_catalogue())

  # Focus on the operation's select: `handle_event/4` has read the
  # catalogue of a host that reloads on its own again, so the select opens
  # on the current list. Read-only editors too: it changes nothing.
  defp event("refresh_catalogue", _params, socket), do: {:noreply, socket}

  # The YAML editor asks about a database a written route may use: read
  # once per vocabulary, off the LiveView. Read-only editors too: it
  # changes nothing.
  defp event("written_routes_describe", %{"bean" => bean} = params, socket)
       when is_binary(bean) do
    host = socket.assigns.vocabulary_for
    request = describe_request(params)
    key = {host, bean, request}

    cond do
      is_nil(request) ->
        Logger.warning(
          "#{name(socket)} editor ignored written_routes_describe: no name in #{inspect(params)}"
        )

        {:noreply, socket}

      # No vocabulary yet, or none for this host: nothing to describe.
      is_nil(host) ->
        {:noreply, socket}

      not describe_due?(Map.get(socket.assigns.described, key, :never)) ->
        {:noreply, socket}

      true ->
        plugin = socket.assigns.editor.step.plugin
        tenant = socket.assigns.tenant_id
        object = describe_object(request)

        {:noreply,
         socket
         |> assign(:described, Map.put(socket.assigns.described, key, :asked))
         |> Phoenix.LiveView.start_async({:describe, host, bean, request}, fn ->
           PluginHosts.describe(plugin, host, tenant, bean, object)
         end)}
    end
  end

  defp event("written_routes_describe", params, socket) do
    Logger.warning("#{name(socket)} editor ignored written_routes_describe: #{inspect(params)}")
    {:noreply, socket}
  end

  # The YAML editor has mounted: it gets the stored text (the page may
  # have rendered an older one) and the findings of a fresh check.
  # Read-only editors too: it changes nothing.
  defp event("written_routes_open", _params, socket) do
    case Map.get(settings(socket.assigns.settings), "definition") do
      text when is_binary(text) ->
        {:noreply,
         socket
         |> push_definition(text)
         |> start_check(true)
         |> assign(schema_inputs: nil, vocabulary_open?: true)
         |> start_vocabulary(true)}

      _other ->
        Logger.warning("#{name(socket)} editor ignored written_routes_open: no document")
        {:noreply, socket}
    end
  end

  defp event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "#{name(socket)} editor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  # Reload: the host reads its operations again (`PluginHosts.reload/3`),
  # off the LiveView, and the catalogue follows.
  defp event("reload_host", _params, socket) do
    editor = socket.assigns.editor
    kind = editor.step.plugin
    host = host(settings(socket.assigns.settings))
    tenant_id = socket.assigns.tenant_id

    cond do
      socket.assigns.reload == :running ->
        {:noreply, socket}

      is_nil(host) or not PluginHosts.reloadable?(kind, host, tenant_id) or
          host not in PluginHosts.names_for(kind, tenant_id) ->
        Logger.warning("#{name(socket)} editor: reload of #{inspect(host)} refused")
        {:noreply, socket}

      true ->
        {:noreply,
         socket
         |> assign(:reload, :running)
         |> Phoenix.LiveView.start_async(:reload, fn ->
           PluginHosts.reload(kind, host, tenant_id)
         end)}
    end
  end

  defp event("toggle_try", _params, socket),
    do: {:noreply, assign(socket, :try_open, not socket.assigns.try_open)}

  defp event("try_sample", params, socket) do
    prefix = "#{socket.assigns.prefix}-try-"
    rows = try_rows(socket.assigns.settings, socket.assigns.try_samples)

    with [field] <- Map.get(params, "_target"),
         ^prefix <> index <- field,
         {at, ""} <- Integer.parse(index),
         %{name: name} <- Enum.find(rows, &(&1.at == at)),
         value when is_binary(value) <- Map.get(params, field) do
      {:noreply, assign(socket, :try_samples, Map.put(socket.assigns.try_samples, name, value))}
    else
      _other ->
        if Map.get(params, "_target") == ["#{socket.assigns.prefix}-try-body"] do
          {:noreply,
           assign(socket, :try_body, Map.get(params, "#{socket.assigns.prefix}-try-body", ""))}
        else
          Logger.warning(
            "#{name(socket)} editor ignored a try change: #{inspect(Map.keys(params))}"
          )

          {:noreply, socket}
        end
    end
  end

  # Try: one real call with the sample values (`Step.try_call/5`), off
  # the LiveView; nothing is recorded or written.
  defp event("try", _params, socket) do
    %{editor: editor, settings: raw, try_samples: samples, try_body: body, tenant_id: tenant} =
      socket.assigns

    if socket.assigns.try_result == :running do
      {:noreply, socket}
    else
      settings = settings(raw)
      samples = Map.new(try_rows(settings, samples), &{&1.name, &1.value})
      body = if Map.has_key?(settings, "source"), do: body

      {:noreply,
       socket
       |> assign(:try_result, :running)
       |> Phoenix.LiveView.start_async(:try, fn ->
         Step.try_call(editor.step, settings, samples, body, tenant)
       end)}
    end
  end

  defp event("change", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)
    op_key = socket.assigns.editor.step.op_key
    host = "#{prefix}-host"
    operation = "#{prefix}-operation"
    send_body = "#{prefix}-send-body"
    content_type = "#{prefix}-content-type"

    case {Map.get(params, "_target"), Map.get(params, host), Map.get(params, operation)} do
      # The select; a change event without `_target` is the select's too.
      {target, name, _op} when target in [nil, [host]] and is_binary(name) ->
        put_settings(socket, put_text(settings, "host", name))

      {[^operation], _name, op} when is_binary(op) ->
        put_settings(socket, put_text(settings, op_key, op))

      {[^send_body], _name, _op} ->
        put_settings(socket, put_send_body(settings, Map.get(params, send_body) == "true"))

      {[^content_type], _name, _op} when is_binary(:erlang.map_get(content_type, params)) ->
        put_settings(socket, put_text(settings, "content_type", Map.fetch!(params, content_type)))

      {[field], _name, _op} when is_binary(field) and is_map_key(params, field) ->
        input_change(socket, settings, field, Map.fetch!(params, field))

      _other ->
        Logger.warning("#{name(socket)} editor ignored a change: #{inspect(Map.keys(params))}")
        {:noreply, socket}
    end
  end

  # The written document from the YAML editor, stored as typed (an empty
  # one stays written here, and save says it is empty).
  defp event("written_routes_change", %{"text" => text}, socket) when is_binary(text) do
    settings = settings(socket.assigns.settings)

    if Map.has_key?(settings, "definition") do
      # At most the last 20, should the page give none back.
      socket =
        assign(
          socket,
          :sent_definitions,
          Enum.take(socket.assigns.sent_definitions ++ [text], -20)
        )

      put_settings(socket, Map.put(settings, "definition", text))
    else
      Logger.warning("#{name(socket)} editor ignored written_routes_change: no document")
      {:noreply, socket}
    end
  end

  # Where the operation is: "written" puts a starter document in
  # `definition` (and `main` as the entry when none is named) when the
  # chosen host takes written routes; "host" drops the document and keeps
  # the entry's name.
  defp event("route_source", %{"source" => source}, socket) when source in ["host", "written"] do
    %{editor: %{step: step}, settings: raw} = socket.assigns
    settings = settings(raw)
    host = host(settings)

    cond do
      not step.definitions? ->
        Logger.warning("#{name(socket)} editor ignored route_source: the step takes no document")
        {:noreply, socket}

      source == "host" ->
        put_settings(socket, Map.delete(settings, "definition"))

      Map.has_key?(settings, "definition") ->
        {:noreply, socket}

      is_binary(host) and PluginHosts.written_routes?(step.plugin, host, socket.assigns.tenant_id) ->
        settings =
          settings
          |> Map.put("definition", @starter_definition)
          |> then(&if(text(&1, step.op_key), do: &1, else: Map.put(&1, step.op_key, "main")))

        put_settings(socket, settings)

      true ->
        Logger.warning(
          "#{name(socket)} editor ignored route_source written: host #{inspect(host)} takes no written routes"
        )

        {:noreply, socket}
    end
  end

  # From: the kind select or the name/path field. It stays stored
  # explicitly (the picker drops a role set to its side's whole body,
  # which here is a choice like any other), as a Request step's.
  defp event("location", params, socket) do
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
        Logger.warning(
          "#{name(socket)} editor ignored a location change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  # A row's "Leave out when empty".
  defp event("omit", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    with [field] <- Map.get(params, "_target"),
         {:ok, at} <- row_index(field, "#{prefix}-omit-", "", inputs(settings)) do
      put_settings(socket, put_omit(settings, at, Map.get(params, field) == "true"))
    else
      _other ->
        Logger.warning(
          "#{name(socket)} editor ignored an omit change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  # A row's destination (`as`), stored as chosen.
  defp event("as", %{"row" => row, "as" => as}, socket)
       when as in ["field", "header", "property"] do
    settings = settings(socket.assigns.settings)

    case Integer.parse(to_string(row)) do
      {at, ""} when at >= 0 ->
        if at < length(inputs(settings)) and socket.assigns.editor.step.input_destinations? do
          put_settings(socket, put_row(settings, at, &Map.put(&1, "as", as)))
        else
          Logger.warning("#{name(socket)} editor ignored as #{inspect(as)} of row #{row}")
          {:noreply, socket}
        end

      _other ->
        Logger.warning("#{name(socket)} editor ignored as #{inspect(as)} of row #{inspect(row)}")
        {:noreply, socket}
    end
  end

  # An input the operation lists (`listed/2`), added as a row with an
  # empty value, where the list says it goes.
  defp event("add_listed", %{"name" => name} = params, socket) when is_binary(name) do
    settings = settings(socket.assigns.settings)
    as = Map.get(params, "as")

    case Enum.find(listed_rows(socket.assigns, settings), &(&1.name == name and &1.as == as)) do
      %{status: :missing} = listed ->
        put_settings(socket, add_listed(socket.assigns.editor.step, settings, [listed]))

      other ->
        Logger.warning(
          "#{name(socket)} editor ignored add_listed #{inspect(name)} as #{inspect(as)}: #{inspect(other && other.status)}"
        )

        {:noreply, socket}
    end
  end

  defp event("add_all_listed", _params, socket) do
    settings = settings(socket.assigns.settings)

    case Enum.filter(listed_rows(socket.assigns, settings), &(&1.status == :missing)) do
      [] ->
        Logger.warning("#{name(socket)} editor ignored add_all_listed: nothing is missing")
        {:noreply, socket}

      missing ->
        put_settings(socket, add_listed(socket.assigns.editor.step, settings, missing))
    end
  end

  defp event("add_input", _params, socket) do
    settings = settings(socket.assigns.settings)
    inputs = inputs(settings) ++ [%{"name" => "", "value" => ""}]
    put_settings(socket, Map.put(settings, "inputs", inputs))
  end

  defp event("remove_input", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)
    inputs = inputs(settings)

    case Integer.parse(to_string(row)) do
      {at, ""} when at >= 0 and at < length(inputs) ->
        put_settings(socket, put_inputs(settings, List.delete_at(inputs, at)))

      _other ->
        Logger.warning("#{name(socket)} editor ignored remove_input #{inspect(row)}")
        {:noreply, socket}
    end
  end

  # A To row's output or location.
  defp event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    outputs = Step.outputs(socket.assigns.editor.step)

    case TargetList.changed(params, prefix, rows(settings), side(settings), outputs) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning(
          "#{name(socket)} editor ignored a To row change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  defp event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)
    outputs = Step.outputs(socket.assigns.editor.step)
    put_settings(socket, put_rows(settings, TargetList.add(rows(settings), outputs)))
  end

  defp event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("#{name(socket)} editor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  defp event(event, params, socket) do
    Logger.warning("#{name(socket)} editor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  # An input row's name or value field.
  defp input_change(socket, settings, field, value) when is_binary(value) do
    prefix = "#{socket.assigns.prefix}-input-"
    inputs = inputs(settings)

    case {row_index(field, prefix, "-name", inputs), row_index(field, prefix, "-value", inputs)} do
      {{:ok, at}, _value} ->
        put_settings(socket, put_row(settings, at, &Map.put(&1, "name", String.trim(value))))

      {_name, {:ok, at}} ->
        put_settings(socket, put_row(settings, at, &put_value(&1, value)))

      _other ->
        Logger.warning("#{name(socket)} editor ignored a change of #{field}")
        {:noreply, socket}
    end
  end

  defp input_change(socket, _settings, field, value) do
    Logger.warning("#{name(socket)} editor ignored a change of #{field} to #{inspect(value)}")
    {:noreply, socket}
  end

  # The row index in `<prefix><n><suffix>`, when that row exists.
  defp row_index(field, prefix, suffix, inputs) do
    with true <- String.starts_with?(field, prefix) and String.ends_with?(field, suffix),
         middle =
           field
           |> String.replace_prefix(prefix, "")
           |> String.replace_suffix(suffix, ""),
         {at, ""} when at >= 0 <- Integer.parse(middle),
         true <- at < length(inputs) do
      {:ok, at}
    else
      _other -> :error
    end
  end

  # A value replaces the row's `from`; an empty one keeps a `from` row as
  # it is (the field shows the place as its placeholder).
  defp put_value(%{"from" => _} = input, value) do
    if value == "",
      do: input,
      else: input |> Map.delete("from") |> Map.put("value", value)
  end

  defp put_value(input, value), do: Map.put(input, "value", value)

  defp put_row(settings, at, fun),
    do: Map.put(settings, "inputs", List.update_at(inputs(settings), at, fun))

  defp put_omit(settings, at, true), do: put_row(settings, at, &Map.put(&1, "omit_empty", true))
  defp put_omit(settings, at, false), do: put_row(settings, at, &Map.delete(&1, "omit_empty"))

  defp put_inputs(settings, []), do: Map.delete(settings, "inputs")
  defp put_inputs(settings, inputs), do: Map.put(settings, "inputs", inputs)

  # Ticked, the side's whole body until the picker says otherwise;
  # unticked, no body and so no type for it.
  # With a body, a row cannot be a field of the input object: one stored
  # so becomes the default, a header.
  defp put_send_body(settings, true) do
    settings
    |> Map.put_new("source", %{"in" => LocationPicker.default_body("source", side(settings))})
    |> then(fn settings ->
      case inputs(settings) do
        [] ->
          settings

        rows ->
          put_inputs(
            settings,
            Enum.map(rows, &if(&1["as"] == "field", do: Map.delete(&1, "as"), else: &1))
          )
      end
    end)
  end

  defp put_send_body(settings, false), do: Map.drop(settings, ["source", "content_type"])

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      notify_step_settings_changed(socket.assigns, settings)

      {:noreply,
       socket
       |> forget_outcomes(settings)
       |> assign(:settings, settings)
       |> assign_catalogue()
       |> start_check()
       |> start_vocabulary()
       |> push_schema_inputs()}
    end
  end

  # A Try's outcome and a Reload's status belong to the host and operation
  # they were for: another host or operation drops them.
  defp forget_outcomes(socket, settings) do
    op_key = socket.assigns.editor.step.op_key
    old = settings(socket.assigns.settings)

    if host(old) == host(settings) and text(old, op_key) == text(settings, op_key) do
      socket
    else
      socket
      |> assign(:try_result, if(socket.assigns.try_result == :running, do: :running))
      |> assign(:reload, if(socket.assigns.reload == :running, do: :running))
    end
  end

  # Every stored setting, string keys: a change keeps what it does not
  # touch. `targets` only when it has rows.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)
    put_rows(settings, TargetList.rows(settings, Step.outputs()))
  end

  defp settings(_settings), do: %{}

  defp host(settings), do: text(settings, "host")

  defp name(socket), do: socket.assigns.editor.step.name

  defp text(settings, key) do
    case Map.get(settings, key) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp inputs(%{"inputs" => inputs}) when is_list(inputs), do: Enum.filter(inputs, &is_map/1)
  defp inputs(_settings), do: []

  defp rows(settings), do: TargetList.rows(settings, Step.outputs())

  defp put_rows(settings, []), do: Map.delete(settings, "targets")
  defp put_rows(settings, rows), do: Map.put(settings, "targets", rows)

  defp side(%{"direction" => "response"}), do: "response"
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

  # The save error about `key` (`Step.init/2` says `<name>: <key>…`),
  # without the step's name in front of it: the field says where it is.
  defp field_error(errors, name, key) do
    prefix = name <> ": "

    Enum.find_value(errors || [], fn message ->
      with true <- String.starts_with?(message, prefix),
           rest = String.replace_prefix(message, prefix, ""),
           true <- String.starts_with?(rest, key) do
        capitalize(rest)
      else
        _other -> nil
      end
    end)
  end

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp empty_targets_note("answer"),
    do:
      "The answer is only kept, for later steps to read: add a Response body row to make it the response."

  defp empty_targets_note(_side),
    do: "The answer is only kept, for later steps to read: add a row to write it somewhere."

  # The inputs the chosen operation's catalogue entry lists, or nil when it
  # lists none: a host may say what an operation takes (`inputs`, each a
  # `name`, an `as` and optionally `required` and `description`), and a
  # Camel host lists what each route's expressions read (`inputs_from`
  # `"expressions"`). An `as` left out is a field. What the step could not
  # send is left out: a name it refuses, and without destinations
  # (Command) anything but a field.
  defp listed(%Step{} = step, %{"inputs" => inputs}) when is_list(inputs) do
    inputs
    |> Enum.flat_map(fn
      %{"name" => name} = input when is_binary(name) ->
        as = listed_as(Map.get(input, "as"))

        if Input.name?(name) and not Step.reserved_input?(step, name) and
             (step.input_destinations? or as == "field") do
          [
            %{
              name: name,
              as: as,
              required?: Map.get(input, "required") == true,
              description: blank_to_nil(Map.get(input, "description"))
            }
          ]
        else
          []
        end

      _other ->
        []
    end)
    |> Enum.uniq_by(&{&1.name, &1.as})
  end

  defp listed(_step, _op), do: nil

  defp listed_as(as) when as in ["header", "property"], do: as
  defp listed_as(_as), do: "field"

  # The chosen operation's catalogue entry, when the host's catalogue is
  # read and lists it. Written here, the entry route as the last check
  # read it: what its expressions read, as a Camel host lists a route's.
  defp chosen_op(assigns, settings) do
    host = host(settings)
    operation = text(settings, assigns.editor.step.op_key)

    case {written?(assigns.editor.step, settings), assigns.catalogue} do
      {true, _catalogue} ->
        written_op(assigns[:check], operation)

      {false, catalogue} ->
        catalogue_op(catalogue, host, operation)
    end
  end

  defp written_op({:ok, %{inputs: inputs}}, entry) when is_binary(entry) do
    %{
      "name" => entry,
      "inputs" => Enum.map(inputs, &%{"name" => &1.name, "as" => &1.as}),
      "inputs_from" => "expressions"
    }
  end

  defp written_op(_check, _entry), do: nil

  defp catalogue_op(catalogue, host, operation) do
    case catalogue do
      {^host, {:ok, ops}} when is_binary(host) and is_binary(operation) ->
        Enum.find(ops, &(&1["name"] == operation))

      _other ->
        nil
    end
  end

  # Each listed input with what the rows do about it: `:sent` (a row sends
  # it there), `:body` (a field while the step sends a body, which is what
  # the operation reads), `:elsewhere` (a row of that name goes elsewhere,
  # `row_as`) or `:missing`.
  defp listed_rows(assigns, settings) do
    step = assigns.editor.step

    case listed(step, chosen_op(assigns, settings)) do
      nil -> []
      listed -> Enum.map(listed, &Map.put(&1, :status, listed_status(step, &1, settings)))
    end
  end

  defp listed_status(step, listed, settings) do
    source? = Map.has_key?(settings, "source")
    sent = Enum.map(inputs(settings), &{Map.get(&1, "name"), row_as(Map.get(&1, "as"), source?)})

    cond do
      not step.input_destinations? ->
        if Enum.any?(sent, fn {name, _as} -> name == listed.name end),
          do: :sent,
          else: :missing

      {listed.name, listed.as} in sent ->
        :sent

      source? and listed.as == "field" ->
        :body

      Enum.any?(sent, fn {name, _as} -> name == listed.name end) ->
        :elsewhere

      true ->
        :missing
    end
  end

  # Rows for `listed` inputs, each with an empty value and, with
  # destinations, its `as` stored.
  defp add_listed(step, settings, listed) do
    rows =
      Enum.map(listed, fn listed ->
        row = %{"name" => listed.name, "value" => ""}
        if step.input_destinations?, do: Map.put(row, "as", listed.as), else: row
      end)

    Map.put(settings, "inputs", inputs(settings) ++ rows)
  end

  # What the list says about a row: nil (it lists the row, or lists
  # nothing), `:unlisted`, or `{:elsewhere, as}` when it lists the name
  # going elsewhere.
  defp row_listed(_step, nil, _row), do: nil
  defp row_listed(_step, _listed, %{name_error: error}) when is_binary(error), do: nil

  defp row_listed(step, listed, row) do
    named = Enum.filter(listed, &(&1.name == row.name))

    cond do
      named == [] ->
        :unlisted

      not step.input_destinations? or Enum.any?(named, &(&1.as == row.as)) ->
        nil

      true ->
        case Enum.find(named, &(&1.as in row.as_choices)) do
          nil -> nil
          other -> {:elsewhere, other.as}
        end
    end
  end

  # The input rows, each with what the chosen operation's list says of it,
  # and that list.
  defp input_assigns(assigns, step, chosen_op, settings) do
    listed = listed(step, chosen_op)
    source? = Map.has_key?(settings, "source")
    listed_rows = listed_rows(assigns, settings)

    [
      inputs:
        settings
        |> inputs()
        |> Enum.with_index()
        |> Enum.map(fn {i, at} ->
          row = input_row(step, i, at, source?)
          Map.put(row, :listed, row_listed(step, listed, row))
        end),
      listed: listed && listed_rows,
      listed_missing: Enum.count(listed_rows, &(&1.status == :missing)),
      inferred?: is_map(chosen_op) and chosen_op["inputs_from"] == "expressions"
    ]
  end

  # One input row as the template shows it.
  defp input_row(step, input, at, source?) do
    name = Map.get(input, "name")
    name = if is_binary(name), do: name, else: ""
    {value, placeholder} = field(input)

    %{
      at: at,
      name: name,
      name_error: name_error(step, name),
      value: value,
      placeholder: placeholder,
      omit?: Map.get(input, "omit_empty") == true,
      as: row_as(Map.get(input, "as"), source?),
      as_choices: if(source?, do: ["header", "property"], else: ["field", "header", "property"])
    }
  end

  # Where a row goes as the step reads it (`PluginHosts.Step`): a stored
  # `as`, else a field, or a header with a body.
  defp row_as(as, source?), do: Step.sent_as(as, source?)

  defp as_label("field"), do: "Field"
  defp as_label("header"), do: "Header"
  defp as_label("property"), do: "Property"

  defp name_error(_step, ""), do: "Give the input a name."

  defp name_error(step, name) do
    cond do
      not Input.name?(name) ->
        "Not a name: a letter or _ first, then letters, digits and _ (at most 64)."

      Step.reserved_input?(step, name) ->
        "#{step.name} reserves this name: it would steer the host, not feed the #{step.op_noun}."

      true ->
        nil
    end
  end

  # A row's text and placeholder: a `from` row shows its place.
  defp field(%{"value" => value}) when is_binary(value), do: {value, "(empty text)"}

  defp field(%{"from" => from}) do
    case Location.parse(from) do
      {:ok, location} -> {"", "Read from the #{Location.describe(location)}"}
      {:error, _message} -> {"", "Read from a place"}
    end
  end

  defp field(_input), do: {"", "(empty text)"}

  @doc "The LiveComponent's `render/1`."
  # Each branch picks one assign of a flat list the template reads; split,
  # the list would be read across helpers that each repeat its conditions.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def render(%__MODULE__{} = editor, assigns) do
    step = editor.step
    kind = step.plugin
    settings = settings(assigns.settings)
    host = host(settings)
    operation = text(settings, step.op_key)

    ops =
      case assigns.catalogue do
        {^host, {:ok, ops}} when is_binary(host) -> ops
        _other -> nil
      end

    # Written here: the operation is an entry of the step's own document,
    # so nothing of the host's catalogue speaks for it.
    written? = step.definitions? and Map.has_key?(settings, "definition")

    takes_written? =
      is_binary(host) and PluginHosts.written_routes?(kind, host, assigns.tenant_id)

    chosen_op = if not written? and ops, do: Enum.find(ops, &(&1["name"] == operation))
    # What the listed inputs read: the host's entry, or the written entry
    # as the last check read it.
    listed_op = if written?, do: chosen_op(assigns, settings), else: chosen_op
    known_host? = host in assigns.hosts

    assigns =
      assign(assigns,
        host: host,
        known_host?: known_host?,
        written?: written?,
        takes_written?: takes_written?,
        route_source?: step.definitions? and (takes_written? or written?),
        definition: written? && definition_text(Map.get(settings, "definition")),
        definition_error: written? && field_error(assigns.errors, step.name, "definition"),
        check_status: written? && check_status(assigns.check, assigns.checking?),
        findings: if(written?, do: findings(assigns.check), else: []),
        entry_routes: entry_routes(written? && assigns.check),
        editor: editor,
        hosts_app: inspect(kind.hosts_app()),
        protocol: known_host? && PluginHosts.describe(kind, host, assigns.tenant_id),
        takes_body?: not known_host? or PluginHosts.http?(kind, host, assigns.tenant_id),
        operation: operation,
        ops: ops,
        op_description: chosen_op && blank_to_nil(chosen_op["description"]),
        known_op?: is_nil(operation) or chosen_op != nil,
        rows: rows(settings),
        side: side(settings),
        values: settings,
        send_body?: Map.has_key?(settings, "source"),
        content_type: text(settings, "content_type"),
        source_error: field_error(assigns.errors, step.name, "source"),
        content_type_error: field_error(assigns.errors, step.name, "content_type"),
        outputs: Step.outputs(step),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        template_suggestions: TemplateSuggestions.for_step(assigns),
        input_class: @input_class,
        select_class: @select_class
      )
      |> assign(input_assigns(assigns, step, listed_op, settings))
      |> assign(
        tool_assigns(
          assigns,
          kind,
          {host, known_host?, ops, chosen_op},
          {written? and takes_written? and is_binary(operation), settings}
        )
      )

    ~H"""
    <div id={@id} data-step-editor={@editor.step.id} class="group/code">
      <.section_toggle id={@id} editing={@editing_in}>Configuration</.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-2 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          {@editor.intro}
        </p>
        <.callout :if={not @configured?} kind={:info} size={:sm} id={"#{@prefix}-no-hosts"}>
          No plugin hosts are configured for this installation. Whoever runs the proxy configures them in the application environment (<code class="font-mono">{@hosts_app}</code>, <code class="font-mono">hosts</code>).
        </.callout>
        <div>
          <label
            for={"#{@prefix}-host"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Host
          </label>
          <select
            id={"#{@prefix}-host"}
            name={"#{@prefix}-host"}
            phx-change="change"
            phx-target={@myself}
            class="alternera-input-sm mt-1 w-full"
          >
            <option value="" selected={is_nil(@host)}>Choose a host...</option>
            <option :for={name <- @hosts} value={name} selected={name == @host}>{name}</option>
            <option :if={@host && not @known_host?} value={@host} selected>{@host}</option>
          </select>
          <div :if={@protocol} class="mt-1 flex flex-wrap items-center gap-2">
            <span id={"#{@prefix}-protocol"} class="text-xs text-gray-500 dark:text-gray-300">
              Protocol: {@protocol.label}
            </span>
            <.badge
              id={"#{@prefix}-recording"}
              color={if(@protocol.recorded?, do: "sky", else: "orange")}
            >
              {if(@protocol.recorded?, do: "Recorded", else: "Not recorded")}
            </.badge>
          </div>
          <p
            :if={@protocol}
            id={"#{@prefix}-recording-note"}
            class="mt-0.5 text-xs text-gray-500 dark:text-gray-300"
          >
            {recording_note(@protocol.recorded?)}
          </p>
          <p
            :if={@host && not @known_host?}
            id={"#{@prefix}-host-unknown"}
            role="note"
            class="mt-0.5 text-xs text-amber-700 dark:text-amber-300"
          >
            No plugin host of this name is open to this tenant: the step fails as unavailable when it runs.
          </p>
          <p
            :if={@configured? and @hosts == [] and is_nil(@host)}
            id={"#{@prefix}-no-tenant-hosts"}
            class="mt-0.5 text-xs text-gray-500 dark:text-gray-300"
          >
            None of this installation's plugin hosts is open to this tenant.
          </p>
        </div>
        <div :if={@route_source?}>
          <div
            id={"#{@prefix}-route-source"}
            role="radiogroup"
            aria-label={"Where the #{@editor.step.op_noun} is"}
            class="alternera-segmented"
          >
            <button
              :for={{source, label} <- [{"host", "On the host"}, {"written", "Written here"}]}
              type="button"
              id={"#{@prefix}-route-source-#{source}"}
              role="radio"
              aria-checked={to_string(@written? == (source == "written"))}
              phx-click="route_source"
              phx-value-source={source}
              phx-target={@myself}
              disabled={@read_only or (source == "written" and not @written? and not @takes_written?)}
              class="alternera-segment px-2 text-xs"
            >
              {label}
            </button>
          </div>
        </div>
        <div :if={@written?}>
          <label
            for={"#{@prefix}-definition-source"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            {capitalize(@editor.step.op_noun)}s written here
          </label>
          <%!-- The proxy's `<.yaml_text_editor>` (`YamlTextEditor`), which a
               package cannot call, written out with language `camel_yaml`
               and no Suggest. --%>
          <div
            id={"#{@prefix}-definition"}
            phx-hook="YamlText"
            phx-update="ignore"
            phx-target={@myself}
            data-events="written_routes"
            data-language="camel_yaml"
            data-editor-src={@editor_src}
            data-read-only={to_string(@read_only)}
            data-ai="false"
            data-editor-parent={"#{@prefix}-definition-editor"}
            data-aria-invalid={@definition_error && "true"}
            data-aria-describedby={@definition_error && "#{@prefix}-definition-error"}
            class={["mt-1 rounded", @definition_error && "ring-1 ring-red-500"]}
          >
            <textarea
              id={"#{@prefix}-definition-source"}
              aria-label={"#{capitalize(@editor.step.op_noun)}s written here"}
              spellcheck="false"
              readonly={@read_only}
              class="alternera-input font-mono text-xs w-full min-h-[12rem]"
            >{@definition}</textarea>
            <div id={"#{@prefix}-definition-editor"}></div>
          </div>
          <p
            :if={@definition_error}
            id={"#{@prefix}-definition-error"}
            class="mt-0.5 text-xs text-red-700 dark:text-red-300"
          >
            {@definition_error}
          </p>
          <p
            :if={@check_status}
            id={"#{@prefix}-definition-check"}
            role="status"
            data-outcome={elem(@check_status, 0)}
            class={[
              "mt-0.5 inline-flex items-center gap-1 text-xs",
              if(elem(@check_status, 0) in [:problems, :unavailable],
                do: "text-amber-700 dark:text-amber-300",
                else: "text-gray-600 dark:text-gray-300"
              )
            ]}
          >
            <.icon
              :if={elem(@check_status, 0) == :checking}
              name="hero-arrow-path"
              class="w-3 h-3 animate-spin"
            />
            <.icon :if={elem(@check_status, 0) == :ok} name="hero-check" class="w-3 h-3" />
            {elem(@check_status, 1)}
          </p>
          <ul
            :if={@findings != []}
            id={"#{@prefix}-definition-findings"}
            class="mt-0.5 space-y-0.5 text-xs"
          >
            <li
              :for={{finding, i} <- Enum.with_index(@findings)}
              id={"#{@prefix}-definition-finding-#{i}"}
              data-severity={finding.severity}
              class="text-gray-700 dark:text-gray-200"
            >
              <span class={[
                "font-medium",
                if(finding.severity == :error,
                  do: "text-red-700 dark:text-red-300",
                  else: "text-amber-700 dark:text-amber-300"
                )
              ]}>
                {if(finding.severity == :error, do: "Error", else: "Warning")}
              </span>
              {if(finding.line, do: "line #{finding.line}: ")}{finding.message}
            </li>
          </ul>
          <p id={"#{@prefix}-definition-note"} class="mt-0.5 text-xs text-gray-500 dark:text-gray-300">
            A YAML document of <code class="font-mono">route:</code>
            entries, and one <code class="font-mono">beans:</code>
            entry for connections the routes name as <code class="font-mono">#name</code>. The host's rules say which components, languages, beans, bean types and host {@editor.step.op_noun}s it may use.
          </p>
          <.callout
            :if={@host && not @takes_written?}
            kind={:warning}
            size={:sm}
            id={"#{@prefix}-definition-unavailable"}
          >
            This host takes no written {@editor.step.op_noun}s, so the step fails until a host that takes them is chosen. The text is kept.
          </.callout>
        </div>
        <div :if={@host}>
          <div class="flex items-center justify-between gap-2">
            <label
              for={"#{@prefix}-operation"}
              class="block text-xs font-medium text-gray-700 dark:text-gray-300"
            >
              {if(@written?, do: "Entry #{@editor.step.op_noun}", else: @editor.op_label)}
            </label>
            <span
              :if={@auto_reload?}
              id={"#{@prefix}-auto-reload"}
              title={"The host reads its #{@editor.step.op_noun}s again whenever a file changes, and this list follows"}
              class="inline-flex items-center gap-1 text-xs text-gray-500 dark:text-gray-300"
            >
              <.icon name="hero-arrow-path" class="w-3 h-3" /> Auto reload is on
            </span>
            <button
              :if={@reloadable? and not @auto_reload? and not @read_only}
              type="button"
              id={"#{@prefix}-reload"}
              phx-click="reload_host"
              phx-target={@myself}
              disabled={@reload == :running}
              title={"Have the host read its #{@editor.step.op_noun}s again, and list them anew"}
              class="alternera-btn alternera-btn-outline alternera-btn-xs gap-1"
            >
              <.icon
                name="hero-arrow-path"
                class={["w-3 h-3", @reload == :running && "animate-spin"]}
              /> {if(@reload == :running, do: "Reloading…", else: "Reload #{@editor.step.op_noun}s")}
            </button>
          </div>
          <p
            :if={match?({_, _}, @reload)}
            id={"#{@prefix}-reload-status"}
            role="status"
            data-outcome={elem(@reload, 0)}
            class={[
              "mt-0.5 text-xs",
              if(elem(@reload, 0) == :ok,
                do: "text-gray-600 dark:text-gray-300",
                else: "text-red-700 dark:text-red-300"
              )
            ]}
          >
            {reload_status(@reload, @editor.step.op_noun)}
          </p>
          <select
            :if={@ops && not @written?}
            id={"#{@prefix}-operation"}
            name={"#{@prefix}-operation"}
            phx-change="change"
            phx-focus={@auto_reload? && "refresh_catalogue"}
            phx-target={@myself}
            class="alternera-input-sm mt-1 w-full font-mono"
          >
            <option value="" selected={is_nil(@operation)}>{@editor.op_choose}</option>
            <option :for={op <- @ops} value={op["name"]} selected={op["name"] == @operation}>
              {op["name"]}
            </option>
            <option :if={not @known_op?} value={@operation} selected>{@operation}</option>
          </select>
          <input
            :if={is_nil(@ops) and not @written?}
            type="text"
            id={"#{@prefix}-operation"}
            name={"#{@prefix}-operation"}
            value={@operation || ""}
            placeholder={@editor.op_placeholder}
            autocomplete="off"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            class="alternera-input-sm mt-1 w-full font-mono"
          />
          <%!-- Written here: the document's routes, as the last check read
               them, are suggested. --%>
          <.suggest_input
            :if={@written?}
            id={"#{@prefix}-operation"}
            name={"#{@prefix}-operation"}
            value={@operation || ""}
            suggestions={@entry_routes}
            placeholder="main"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            wrapper_class="mt-1"
            class="alternera-input-sm w-full font-mono"
          />
          <p
            :if={@op_description}
            id={"#{@prefix}-operation-description"}
            class="mt-0.5 text-xs text-gray-500 dark:text-gray-300"
          >
            {@op_description}
          </p>
          <p
            :if={@written?}
            id={"#{@prefix}-operation-entry-note"}
            class="mt-0.5 text-xs text-gray-500 dark:text-gray-300"
          >
            The {@editor.step.op_noun} of the document above whose from is <code class="font-mono">direct:{@operation || "name"}</code>.
          </p>
          <p
            :if={@ops != nil and not @known_op? and not @written?}
            id={"#{@prefix}-operation-unknown"}
            role="note"
            class="mt-0.5 text-xs text-amber-700 dark:text-amber-300"
          >
            The host does not list this {@editor.step.op_noun}: the step fails when it runs unless the host serves it by then.
          </p>
          <p
            :if={is_nil(@ops) and not @written?}
            id={"#{@prefix}-operation-offline"}
            class="mt-0.5 text-xs text-gray-500 dark:text-gray-300"
          >
            The host is not running, so the list of its {@editor.step.op_noun}s is not available: type the {@editor.step.op_noun}'s name.
          </p>
          <div :if={@listed} id={"#{@prefix}-listed"} class="mt-1.5 space-y-1">
            <div class="flex items-center justify-between gap-2">
              <span class="text-xs text-gray-600 dark:text-gray-300">
                {listed_heading(@inferred?, @listed, @editor.step.op_noun)}
              </span>
              <button
                :if={@listed_missing > 1 and not @read_only}
                type="button"
                id={"#{@prefix}-listed-add-all"}
                phx-click="add_all_listed"
                phx-target={@myself}
                class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
              >
                <.icon name="hero-plus" class="w-3 h-3" /> Add the {@listed_missing} missing
              </button>
            </div>
            <ul :if={@listed != []} class="space-y-0.5">
              <li
                :for={{listed, i} <- Enum.with_index(@listed)}
                id={"#{@prefix}-listed-#{i}"}
                data-status={listed.status}
                class="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-xs"
              >
                <code class="font-mono text-gray-800 dark:text-gray-100">{listed.name}</code>
                <span
                  :if={@editor.step.input_destinations?}
                  class="text-gray-500 dark:text-gray-300"
                >
                  {as_label(listed.as)}
                </span>
                <.badge :if={listed.required?} color="gray">Required</.badge>
                <span :if={listed.description} class="text-gray-500 dark:text-gray-300">
                  {listed.description}
                </span>
                <span class="ml-auto">
                  <span
                    :if={listed.status == :sent}
                    class="inline-flex items-center gap-0.5 text-gray-600 dark:text-gray-300"
                  >
                    <.icon name="hero-check" class="w-3 h-3" /> Sent
                  </span>
                  <span :if={listed.status == :body} class="text-gray-600 dark:text-gray-300">
                    In the body
                  </span>
                  <span
                    :if={listed.status == :elsewhere}
                    class="text-amber-700 dark:text-amber-300"
                  >
                    A row sends it elsewhere
                  </span>
                  <button
                    :if={listed.status == :missing and not @read_only}
                    type="button"
                    id={"#{@prefix}-listed-#{i}-add"}
                    phx-click="add_listed"
                    phx-value-name={listed.name}
                    phx-value-as={listed.as}
                    phx-target={@myself}
                    class="alternera-btn alternera-btn-outline alternera-btn-xs gap-1"
                  >
                    <.icon name="hero-plus" class="w-3 h-3" /> Add
                  </button>
                </span>
              </li>
            </ul>
            <p
              :if={@inferred?}
              id={"#{@prefix}-listed-note"}
              class="text-xs text-gray-500 dark:text-gray-300"
            >
              Read from the {@editor.step.op_noun}'s expressions; what a bean, a processor or a query file reads is not seen.
            </p>
          </div>
        </div>

        <div id={"#{@prefix}-inputs"} class="space-y-1.5">
          <div class="flex items-center justify-between">
            <span class="block text-xs font-medium text-gray-700 dark:text-gray-300">Inputs</span>
            <button
              type="button"
              id={"#{@prefix}-input-add"}
              phx-click="add_input"
              phx-target={@myself}
              class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
            >
              <.icon name="hero-plus" class="w-3 h-3" /> Add input
            </button>
          </div>
          <p
            :if={@inputs == []}
            id={"#{@prefix}-inputs-empty"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            No inputs: the {@editor.step.op_noun} gets an empty object.
          </p>
          <div
            :for={input <- @inputs}
            id={"#{@prefix}-input-#{input.at}-row"}
            class="grid grid-cols-1 sm:grid-cols-[minmax(0,1fr)_minmax(0,2fr)_auto] gap-x-2 items-start"
          >
            <div>
              <input
                type="text"
                id={"#{@prefix}-input-#{input.at}-name"}
                name={"#{@prefix}-input-#{input.at}-name"}
                value={input.name}
                placeholder="name"
                aria-label="Input name"
                autocomplete="off"
                spellcheck="false"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                class={[
                  @input_class,
                  "font-mono",
                  input.name_error && input.name != "" && "alternera-input-error"
                ]}
              />
              <p
                :if={input.name_error}
                id={"#{@prefix}-input-#{input.at}-name-error"}
                class="mt-0.5 text-xs text-red-700 dark:text-red-300"
              >
                {input.name_error}
              </p>
              <p
                :if={input.listed == :unlisted}
                id={"#{@prefix}-input-#{input.at}-listed"}
                role="note"
                class="mt-0.5 text-xs text-amber-700 dark:text-amber-300"
              >
                {unlisted_note(@inferred?, @editor.step.op_noun)}
              </p>
              <p
                :if={match?({:elsewhere, _as}, input.listed)}
                id={"#{@prefix}-input-#{input.at}-listed"}
                role="note"
                class="mt-0.5 text-xs text-amber-700 dark:text-amber-300"
              >
                The {@editor.step.op_noun} reads it as a {String.downcase(
                  as_label(elem(input.listed, 1))
                )}.
                <button
                  :if={not @read_only}
                  type="button"
                  id={"#{@prefix}-input-#{input.at}-listed-fix"}
                  phx-click="as"
                  phx-value-row={input.at}
                  phx-value-as={elem(input.listed, 1)}
                  phx-target={@myself}
                  class="underline hover:no-underline"
                >
                  Make it a {String.downcase(as_label(elem(input.listed, 1)))}
                </button>
              </p>
            </div>
            <div>
              <.suggest_input
                id={"#{@prefix}-input-#{input.at}-value"}
                name={"#{@prefix}-input-#{input.at}-value"}
                value={input.value}
                mode="template"
                suggestions={@template_suggestions}
                placeholder={input.placeholder}
                aria-label={"Value of #{input.name}"}
                spellcheck="false"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                class={[@input_class, "font-mono"]}
              />
              <div class="mt-0.5 flex flex-wrap items-center gap-x-3 gap-y-1">
                <label class="inline-flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300">
                  <input type="hidden" name={"#{@prefix}-omit-#{input.at}"} value="false" />
                  <input
                    type="checkbox"
                    id={"#{@prefix}-input-#{input.at}-omit"}
                    name={"#{@prefix}-omit-#{input.at}"}
                    value="true"
                    checked={input.omit?}
                    phx-change="omit"
                    phx-target={@myself}
                    class="alternera-check"
                  /> Leave out when empty
                </label>
                <div
                  :if={@editor.step.input_destinations?}
                  id={"#{@prefix}-input-#{input.at}-as"}
                  role="radiogroup"
                  aria-label={"Where #{input.name} goes"}
                  class="alternera-segmented ml-auto"
                >
                  <button
                    :for={as <- input.as_choices}
                    type="button"
                    id={"#{@prefix}-input-#{input.at}-as-#{as}"}
                    role="radio"
                    aria-checked={to_string(input.as == as)}
                    phx-click="as"
                    phx-value-row={input.at}
                    phx-value-as={as}
                    phx-target={@myself}
                    class="alternera-segment px-2 text-xs"
                  >
                    {as_label(as)}
                  </button>
                </div>
              </div>
            </div>
            <button
              type="button"
              id={"#{@prefix}-input-#{input.at}-remove"}
              phx-click="remove_input"
              phx-value-row={input.at}
              phx-target={@myself}
              title="Remove this input"
              aria-label={"Remove input #{input.name}"}
              class="alternera-icon-btn"
            >
              <.icon name="hero-trash" class="h-3.5 w-3.5" />
            </button>
          </div>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Values are templates of plain variables resolved in this exchange, such as <code class="font-mono">{template_example()}</code>; credentials belong in the host's own configuration. A value that turns out empty is sent as empty text unless Leave out when empty is ticked.
          </p>
          <p
            :if={@editor.step.input_destinations?}
            id={"#{@prefix}-inputs-as-note"}
            class="text-xs text-gray-500 dark:text-gray-300"
          >
            A Field is a field of the body object, read as <code class="font-mono">{"${body[name]}"}</code>; a Header is read as
            <code class="font-mono">{"${header.name}"}</code>
            and a Property as <code class="font-mono">{"${exchangeProperty.name}"}</code>.
          </p>
        </div>

        <div id={"#{@prefix}-body"} class="space-y-2">
          <label
            for={"#{@prefix}-send-body"}
            class="inline-flex items-center gap-1.5 text-sm text-gray-700 dark:text-gray-200"
          >
            <input type="hidden" name={"#{@prefix}-send-body"} value="false" />
            <input
              type="checkbox"
              id={"#{@prefix}-send-body"}
              name={"#{@prefix}-send-body"}
              value="true"
              checked={@send_body?}
              phx-change="change"
              phx-target={@myself}
              class="alternera-check"
            /> Send a body
          </label>
          <%= if @send_body? do %>
            <LocationPicker.grid id={"#{@prefix}-locations"}>
              <LocationPicker.picker
                prefix={@prefix}
                role="source"
                label="From"
                error={@source_error}
                side={@side}
                settings={@values}
                hints={@location_hints}
                target={@myself}
                input_class={@input_class}
                steps_before={@steps_before}
              />
            </LocationPicker.grid>
            <div>
              <label
                for={"#{@prefix}-content-type"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Content type
              </label>
              <input
                type="text"
                id={"#{@prefix}-content-type"}
                name={"#{@prefix}-content-type"}
                value={@content_type || ""}
                placeholder="from the body's own Content-Type"
                autocomplete="off"
                spellcheck="false"
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                aria-invalid={@content_type_error && "true"}
                aria-describedby={@content_type_error && "#{@prefix}-content-type-error"}
                class={[
                  @input_class,
                  "mt-1 font-mono",
                  @content_type_error && "alternera-input-error"
                ]}
              />
              <p
                :if={@content_type_error}
                id={"#{@prefix}-content-type-error"}
                class="mt-0.5 text-xs text-red-700 dark:text-red-300"
              >
                {@content_type_error}
              </p>
            </div>
            <.callout :if={not @takes_body?} kind={:warning} size={:sm} id={"#{@prefix}-body-note"}>
              This host does not serve HTTP, so it takes no body: the step fails when it runs. Untick Send a body, or choose a host that serves HTTP.
            </.callout>
            <p
              :if={@takes_body? and not @editor.step.input_destinations?}
              id={"#{@prefix}-body-note"}
              class="text-xs text-gray-500 dark:text-gray-300"
            >
              With a body, the inputs travel in the call's
              <code class="font-mono">Alternera-Inputs</code>
              header. Only a host that serves HTTP takes a body; another fails the step.
            </p>
            <p
              :if={@takes_body? and @editor.step.input_destinations?}
              id={"#{@prefix}-body-note"}
              class="text-xs text-gray-500 dark:text-gray-300"
            >
              With a body, the body is what the {@editor.step.op_noun} reads, and each input goes as a header or a property. Only a host that serves HTTP takes a body; another fails the step.
            </p>
          <% end %>
        </div>

        <TargetList.list
          prefix={@prefix}
          rows={@rows}
          outputs={@outputs}
          side={@side}
          errors={@errors}
          hints={@location_hints}
          target={@myself}
          input_class={@input_class}
          select_class={@select_class}
          empty_note={empty_targets_note(@side)}
        />

        <.try_panel :if={@try?} {assigns} />
      </div>
    </div>
    """
  end

  # Try: sample values for the inputs (a row whose value holds no template
  # starts with it), a sample body when the step sends one, and the
  # outcome: the answer's body, its headers and the trace, or the error.
  defp try_panel(assigns) do
    ~H"""
    <div id={"#{@prefix}-try"} class="border-t border-gray-200 pt-2 dark:border-gray-700">
      <button
        type="button"
        id={"#{@prefix}-try-toggle"}
        phx-click="toggle_try"
        phx-target={@myself}
        aria-expanded={to_string(@try_open)}
        class="inline-flex items-center gap-1 text-xs font-medium text-gray-700 dark:text-gray-200"
      >
        <%!-- The proxy's `<.disclosure_chevron open size={:sm}>`, which a
             package cannot call: the chevron turns on `data-open`. --%>
        <span
          class="hero-chevron-right alternera-chevron w-3.5 h-3.5"
          data-open={@try_open && "true"}
          aria-hidden="true"
        /> Try the {@editor.step.op_noun}
      </button>
      <div :if={@try_open} id={"#{@prefix}-try-panel"} class="mt-1.5 space-y-1.5">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Calls the {@editor.step.op_noun} once, for real, with the values below instead of the templates, over the host's port: nothing is recorded or written, but what the {@editor.step.op_noun} does, it does.
        </p>
        <div
          :for={row <- @try_rows}
          class="grid grid-cols-[minmax(0,1fr)_minmax(0,2fr)] items-center gap-x-2"
        >
          <label for={"#{@prefix}-try-#{row.at}"} class="truncate text-xs">
            <code class="font-mono text-gray-800 dark:text-gray-100">{row.name}</code>
            <span :if={@editor.step.input_destinations?} class="text-gray-500 dark:text-gray-300">
              {as_label(row.as)}
            </span>
          </label>
          <input
            type="text"
            id={"#{@prefix}-try-#{row.at}"}
            name={"#{@prefix}-try-#{row.at}"}
            value={row.value}
            autocomplete="off"
            spellcheck="false"
            phx-change="try_sample"
            phx-debounce="200"
            phx-target={@myself}
            class="alternera-input-sm w-full font-mono"
          />
        </div>
        <div :if={@send_body?}>
          <label
            for={"#{@prefix}-try-body"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Body
          </label>
          <textarea
            id={"#{@prefix}-try-body"}
            name={"#{@prefix}-try-body"}
            rows="3"
            spellcheck="false"
            phx-change="try_sample"
            phx-debounce="200"
            phx-target={@myself}
            class="alternera-input-sm mt-1 w-full font-mono"
          >{@try_body}</textarea>
        </div>
        <button
          type="button"
          id={"#{@prefix}-try-run"}
          phx-click="try"
          phx-target={@myself}
          disabled={@try_result == :running}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
        >
          <.icon
            name={if(@try_result == :running, do: "hero-arrow-path", else: "hero-play")}
            class={["w-3 h-3", @try_result == :running && "animate-spin"]}
          /> {if(@try_result == :running, do: "Calling…", else: "Call")}
        </button>
        <.try_outcome :if={match?({_, _}, @try_result)} prefix={@prefix} result={@try_result} />
      </div>
    </div>
    """
  end

  attr(:prefix, :string, required: true)
  attr(:result, :any, required: true)

  defp try_outcome(%{result: {:ok, answer}} = assigns) do
    assigns = assign(assigns, answer: answer, body: shown_body(answer.body))

    ~H"""
    <div id={"#{@prefix}-try-result"} data-outcome="ok" class="space-y-1 text-xs">
      <div class="flex items-center justify-between gap-2">
        <p class="text-gray-600 dark:text-gray-300">
          <.badge color="sky">Answered</.badge>
          in {@answer.ms} ms
        </p>
        <.editor_find
          :if={@body not in [nil, ""]}
          id={"#{@prefix}-try-result-body-find"}
          target_id={"#{@prefix}-try-result-body"}
          mode="text"
          placeholder="Find in body"
          input_class="w-36"
        />
      </div>
      <pre
        id={"#{@prefix}-try-result-body"}
        class="max-h-64 overflow-auto rounded bg-gray-50 p-2 font-mono text-gray-800 dark:bg-gray-900/60 dark:text-gray-100"
      >{@body}</pre>
      <div :if={@answer.headers != %{}} id={"#{@prefix}-try-result-headers"}>
        <span class="font-medium text-gray-700 dark:text-gray-300">Headers</span>
        <ul class="font-mono">
          <li :for={{name, value} <- Enum.sort(@answer.headers)} class="break-all">
            {name}: {value}
          </li>
        </ul>
      </div>
      <.try_trace prefix={@prefix} trace={@answer.trace} omitted={@answer.trace_omitted} />
    </div>
    """
  end

  defp try_outcome(%{result: {:error, error}} = assigns) do
    assigns = assign(assigns, error: error, where: error_where(error))

    ~H"""
    <div id={"#{@prefix}-try-result"} data-outcome="error" role="alert" class="space-y-1 text-xs">
      <p class="text-red-700 dark:text-red-300">
        <.badge color="orange">Failed</.badge>
        <code class="font-mono">{@error["type"]}</code>{if(@error["status"],
          do: " (#{@error["status"]})"
        )}: {@error["message"]}<span :if={@where} id={"#{@prefix}-try-result-where"}> ({@where})</span>
      </p>
      <p :if={@error["at"]} id={"#{@prefix}-try-result-at"} class="text-gray-600 dark:text-gray-300">
        At {@error["at"]}<span :if={@error["exception"]}>,
        <code class="font-mono">{@error["exception"]}</code></span>
      </p>
      <p :if={@error["on_purpose"]} class="text-gray-600 dark:text-gray-300">
        The {@error["type"]} the route chose, as a Fail step's.
      </p>
      <.try_trace
        prefix={@prefix}
        trace={List.wrap(@error["trace"])}
        omitted={@error["trace_omitted"] || 0}
      />
    </div>
    """
  end

  attr(:prefix, :string, required: true)
  attr(:trace, :list, required: true)
  attr(:omitted, :integer, required: true)

  # A label longer than this (a SQL query, say) shows its start and unfolds
  # (`Plugin.Editor.CappedText`, as in the execution view).
  @trace_label_cap 120

  defp try_trace(assigns) do
    lines =
      assigns.trace
      |> Enum.with_index()
      |> Enum.map(fn {step, index} ->
        label = trace_label(step)
        long? = CappedText.long?(label, @trace_label_cap)

        %{
          index: index,
          label: label,
          long?: long?,
          line: trace_line(step, if(long?, do: "", else: label))
        }
      end)

    assigns = assign(assigns, lines: lines, label_cap: @trace_label_cap)

    ~H"""
    <div :if={@trace != []} id={"#{@prefix}-try-result-trace"}>
      <span class="font-medium text-gray-700 dark:text-gray-300">Trace</span>
      <p :if={@omitted > 0} class="text-gray-500 dark:text-gray-300">
        {@omitted} earlier step(s) left out
      </p>
      <ol class="font-mono">
        <li
          :for={line <- @lines}
          id={"#{@prefix}-try-result-trace-#{line.index}"}
          class="break-all"
        >
          {line.line}
          <CappedText.capped_text
            :if={line.long?}
            id={"#{@prefix}-try-result-trace-#{line.index}-label"}
            text={line.label}
            cap={@label_cap}
          />
        </li>
      </ol>
    </div>
    """
  end

  defp trace_label(%{"label" => label}) when not is_nil(label), do: to_string(label)
  defp trace_label(_step), do: ""

  defp trace_line(%{} = step, label) do
    where = Enum.join(Enum.reject([step["route"], step["step"]], &is_nil/1), " › ")
    label = if label != "", do: " " <> label, else: ""
    ms = if is_integer(step["ms"]), do: " · #{step["ms"]} ms", else: ""
    where <> label <> ms
  end

  defp trace_line(other, _label), do: inspect(other)

  defp shown_body(body) when is_binary(body), do: body
  defp shown_body(nil), do: "(no body)"
  defp shown_body(body), do: Jason.encode!(body, pretty: true)

  # The rows a Try sends: every input row with a name, its sample (what the
  # user typed, else the row's value when it holds no template).
  defp try_rows(settings, samples) do
    settings = settings(settings)
    source? = Map.has_key?(settings, "source")

    settings
    |> inputs()
    |> Enum.with_index()
    |> Enum.flat_map(fn {row, at} ->
      name = row |> Map.get("name") |> to_string() |> String.trim()
      value = Map.get(row, "value")

      default =
        if is_binary(value) and not String.contains?(value, "${"), do: value, else: ""

      if name == "",
        do: [],
        else: [
          %{
            at: at,
            name: name,
            as: row_as(Map.get(row, "as"), source?),
            value: Map.get(samples, name, default)
          }
        ]
    end)
  end

  # Reload's and Try's: whether each shows, and Try's rows.
  # A written entry may be tried whenever the host takes written routes:
  # the catalogue does not list it.
  defp tool_assigns(assigns, kind, {host, known_host?, ops, chosen_op}, {written_try?, settings}) do
    [
      reloadable?:
        known_host? and ops != nil and PluginHosts.reloadable?(kind, host, assigns.tenant_id),
      auto_reload?:
        known_host? and ops != nil and PluginHosts.auto_reload?(kind, host, assigns.tenant_id),
      try?: known_host? and (chosen_op != nil or written_try?) and not assigns.read_only,
      try_rows: try_rows(settings, assigns.try_samples)
    ]
  end

  # The check's status line: `{outcome, text}`, or nil when there is no
  # check to speak of. Errors and warnings are counted in words.
  defp check_status(_check, true), do: {:checking, "Checking…"}
  defp check_status(nil, false), do: nil
  defp check_status({:error, message}, false), do: {:unavailable, "Could not check: #{message}"}

  defp check_status({:ok, _result} = check, false) do
    case findings(check) do
      [] ->
        {:ok, "No problems found"}

      findings ->
        errors = Enum.count(findings, &(&1.severity == :error))
        warnings = length(findings) - errors

        text =
          [{errors, "error"}, {warnings, "warning"}]
          |> Enum.reject(fn {n, _word} -> n == 0 end)
          |> Enum.map_join(", ", fn {n, word} -> "#{n} #{word}#{if n == 1, do: "", else: "s"}" end)

        {:problems, text}
    end
  end

  # The document's routes as the last check read them, for the entry.
  defp entry_routes({:ok, %{routes: routes}}), do: routes
  defp entry_routes(_check), do: []

  # The host's findings of the last check; what the entry reads against
  # the rows (`:inputs`) is the listed inputs' to say.
  defp findings({:ok, %{diagnostics: diagnostics}}),
    do: Enum.filter(diagnostics, &(&1.kind == :routes))

  defp findings(_check), do: []

  defp reload_status({:ok, count}, noun),
    do: "Reloaded: the host serves #{count} #{noun}#{if count == 1, do: "", else: "s"}."

  defp reload_status({:error, message}, _noun), do: message

  defp listed_heading(true, [], noun), do: "The #{noun}'s expressions read no inputs."
  defp listed_heading(true, _listed, noun), do: "The #{noun}'s expressions read:"
  defp listed_heading(false, [], noun), do: "The #{noun} takes no inputs."
  defp listed_heading(false, _listed, noun), do: "The #{noun} takes:"

  defp unlisted_note(true, noun), do: "Not read in the #{noun}'s expressions: check the spelling."

  defp unlisted_note(false, noun), do: "The #{noun} does not list this input."

  defp recording_note(true), do: "Each call is an exchange of its own in the monitor."

  # `Step`'s frame record is built only when the preview plays the step:
  # a live run's summary has the host and the operation, no input or answer.
  defp recording_note(false),
    do:
      "Calls go over the host's port and leave no exchange. On live traffic the step keeps its host and operation, not the input or the answer; playing it in the preview saves both."

  # A stored document as the textarea shows it: a browser drops the
  # newline right after `<textarea>`, so one goes first to keep the text's
  # own leading newline.
  defp definition_text(text) when is_binary(text), do: "\n" <> text
  defp definition_text(_other), do: "\n"

  # Where the host says a written document is wrong, when it says.
  defp error_where(%{"line" => line} = error) when is_integer(line) do
    case error["column"] do
      column when is_integer(column) -> "line #{line}, column #{column}"
      _other -> "line #{line}"
    end
  end

  defp error_where(_error), do: nil

  defp blank_to_nil(text) when is_binary(text) do
    if String.trim(text) == "", do: nil, else: text
  end

  defp blank_to_nil(_other), do: nil

  defp template_example, do: "${path.id}"
end
