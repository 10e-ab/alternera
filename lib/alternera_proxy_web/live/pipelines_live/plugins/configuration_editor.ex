defmodule AlterneraProxyWeb.PipelinesLive.Plugins.ConfigurationEditor do
  @moduledoc """
  Editor for a Configuration step's settings
  (`AlterneraProxy.Plugins.Configuration`), mounted by the pipeline editor
  once per step: the retry policy, the read timeout, the upstream
  protocol preference, the spool threshold, the large-body recording,
  whether the exchange and its pipeline executions are recorded, whether a
  response body is recorded decompressed, whether a reverse site adds its
  Server-Timing, whether pipeline calls carry a traceparent, and the header
  names, query parameter names and request and response body patterns
  redacted in what is recorded, and how much the error answer of a failed
  exchange tells. Each is optional ("Use Tenant Default", "Use
  Site Default" or an empty list leaves the key out). Values and ranges are
  `Plugins.Configuration.Overrides`'.

  The plugin is in every edition, its proxy keys are not: without the
  `:configuration_plugin` licence feature they are shown read-only under a
  licence note (a stored value stays and is not applied) and a change to
  one is ignored, while the Plugin settings group
  (`ConfigurationEditor.PluginSettingsGroup`, the step's `plugins` key)
  stays editable.

  Assigns from the pipeline editor: `id`, `prefix` (the step's DOM id,
  which every DOM id and input name here starts with), `node_key`,
  `settings`, `errors`, `tenant_id`, `pipeline_id` (for the review of a
  changed step default, `ConfigurationEditor.StepDefaultsReview`, which
  asks `notify` to apply it with `%{apply_step_defaults: changes}`),
  `read_only` and `notify` (it ignores
  the others the pipeline
  editor passes every step editor). Each field reports its change on its
  own, the timeout, the spool threshold and the four lists as they are
  typed (debounced 300 ms); the new settings go to the pipeline editor with
  `PipelinesLive.Editor.notify_step_settings_changed/2`. A timeout or spool
  threshold that is not a whole number is kept as typed, and the save names
  it at this step. A list is typed one entry per line and stored as a
  list of strings, blank lines dropped; a body pattern that does not
  compile is kept as typed, and the save names it at this step.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Plugin.Editor.HeaderSuggestions
  alias AlterneraProxy.Plugins.Configuration.Overrides
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields
  alias AlterneraProxyWeb.PipelinesLive.Plugins.ConfigurationEditor.PluginSettingsGroup
  alias AlterneraProxyWeb.PipelinesLive.Plugins.ConfigurationEditor.StepDefaultsReview

  @fields [
    {"retry_policy", "retry-policy"},
    {"timeout_ms", "timeout-ms"},
    {"protocol_preference", "protocol-preference"},
    {"spool_threshold_bytes", "spool-threshold-bytes"},
    {"large_body_recording", "large-body-recording"},
    {"record_exchange", "record-exchange"},
    {"record_execution", "record-execution"},
    {"response_decompression", "response-decompression"},
    {"send_server_timing", "send-server-timing"},
    {"pipeline_calls_send_traceparent", "pipeline-calls-send-traceparent"},
    {"redact_headers", "redact-headers"},
    {"redact_query_params", "redact-query-params"},
    {"redact_request_body", "redact-request-body"},
    {"redact_response_body", "redact-response-body"},
    {"error_detail", "error-detail"},
    {"request_body_index", "request-body-index"},
    {"response_body_index", "response-body-index"}
  ]

  # The fields typed as whole numbers. A value that is not one is kept as
  # typed, and the save names it at this step.
  @integer_fields ["timeout_ms", "spool_threshold_bytes"]

  # The fields typed one entry per line into a textarea and stored as a
  # list of strings.
  @list_fields ~w(redact_headers redact_query_params redact_request_body redact_response_body)

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:errors, fn -> [] end)
      |> assign_new(:read_only, fn -> false end)
      |> assign_new(:editing_in, fn -> nil end)
      |> assign_new(:name_hints, fn -> %{} end)
      |> assign_new(:pipeline_id, fn -> nil end)
      |> assign_new(:tenant_id, fn -> nil end)
      |> assign_new(:review_open, fn -> nil end)
      |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])
      |> assign_review()

    {:ok, socket}
  end

  # A step default changed against the saved pipeline, for the plugins
  # this step names (`StepDefaultsReview`). A review open on a plugin that
  # no longer needs one closes.
  defp assign_review(socket) do
    ids = socket.assigns.settings |> PluginSettingsGroup.plugins() |> Map.keys()
    names = Map.new(PluginSettingsGroup.offered(), fn {id, name, _module} -> {id, name} end)

    review =
      StepDefaultsReview.for_plugins(
        socket.assigns.tenant_id,
        socket.assigns.pipeline_id,
        ids,
        names
      )

    socket = assign(socket, review: review, review_names: names)

    if socket.assigns.review_open && not Map.has_key?(review, socket.assigns.review_open),
      do: assign(socket, :review_open, nil),
      else: socket
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ConfigurationEditor #{event} refused: the pipeline editor is read-only (#{inspect(params)})"
    )

    {:noreply, socket}
  end

  # A field's change. The params carry whichever of this step's fields the
  # form sent; a field not among them keeps its value. Without the licence
  # feature the proxy keys are read-only, and a change is ignored.
  def handle_event("change", params, socket) do
    if Licensing.feature_enabled?(Overrides.feature()) do
      change(params, socket)
    else
      Logger.warning(
        "ConfigurationEditor change refused: #{Overrides.feature()} is not licensed (#{inspect(params)})"
      )

      {:noreply, socket}
    end
  end

  def handle_event("add_plugin", %{"plugin" => id}, socket) when id != "" do
    update_plugins(socket, &Map.put_new(&1, id, %{}))
  end

  # A plugin's step default (`step_defaults`): On error or the timeout.
  def handle_event("plugin_default", %{"plugin_defaults" => %{} = changed}, socket) do
    update_plugins(socket, fn plugins ->
      Enum.reduce(changed, plugins, fn {id, %{} = values}, acc ->
        Enum.reduce(values, acc, fn {key, raw}, acc ->
          value = PluginSettingsGroup.stored_default(key, raw)

          Map.update(
            acc,
            id,
            PluginSettingsGroup.put_default(%{}, key, value),
            &PluginSettingsGroup.put_default(values_of(&1), key, value)
          )
        end)
      end)
    end)
  end

  # Apply to steps…: the review of a changed default opens.
  def handle_event("step_defaults_review", %{"plugin" => id}, socket) do
    case Map.fetch(socket.assigns.review, id) do
      {:ok, item} ->
        {:noreply,
         assign(socket,
           review_open: id,
           review_ticked: StepDefaultsReview.initially_ticked(item),
           review_tests:
             StepDefaultsReview.tests(socket.assigns.tenant_id, socket.assigns.pipeline_id)
         )}

      :error ->
        Logger.warning("ConfigurationEditor: no step defaults review for #{inspect(id)}")
        {:noreply, socket}
    end
  end

  # A tick changed: the form carries every step (`seen`) and the ticked ones.
  def handle_event("step_defaults_tick", params, socket) do
    ticked =
      params
      |> Map.get("ticked", %{})
      |> Enum.filter(fn {_id, value} -> value == "true" end)
      |> MapSet.new(fn {id, _value} -> id end)

    {:noreply, assign(socket, :review_ticked, ticked)}
  end

  def handle_event("step_defaults_cancel", _params, socket),
    do: {:noreply, assign(socket, :review_open, nil)}

  # Apply: the ticked steps' new values go to the pipeline editor hosting
  # this one, which changes them in the draft.
  def handle_event("step_defaults_apply", _params, socket) do
    with id when is_binary(id) <- socket.assigns.review_open,
         {:ok, item} <- Map.fetch(socket.assigns.review, id) do
      changes = StepDefaultsReview.changes(item, socket.assigns.review_ticked)
      send_update(socket.assigns.notify, %{apply_step_defaults: changes})
      {:noreply, assign(socket, :review_open, nil)}
    else
      _none ->
        Logger.warning("ConfigurationEditor: Apply with no step defaults review open")
        {:noreply, assign(socket, :review_open, nil)}
    end
  end

  def handle_event("remove_plugin", %{"plugin" => id}, socket) do
    update_plugins(socket, &Map.delete(&1, id))
  end

  # The plugin's Add setting select is named `add_field[id]`: a change
  # event carries the input's value, not its `phx-value-*`.
  def handle_event("add_plugin_field", %{"add_field" => %{} = picked}, socket) do
    update_plugins(socket, fn plugins ->
      Enum.reduce(picked, plugins, fn
        {_id, ""}, acc -> acc
        {id, key}, acc -> Map.update(acc, id, %{key => ""}, &Map.put_new(values_of(&1), key, ""))
      end)
    end)
  end

  def handle_event("remove_plugin_field", %{"plugin" => id, "key" => key}, socket) do
    update_plugins(socket, fn plugins ->
      Map.update(plugins, id, %{}, &Map.delete(values_of(&1), key))
    end)
  end

  # One field's input; the params carry `plugin_values[id][key]`.
  def handle_event("plugin_value", %{"plugin_values" => %{} = changed}, socket) do
    update_plugins(socket, fn plugins ->
      Enum.reduce(changed, plugins, fn {id, %{} = values}, acc ->
        Enum.reduce(values, acc, fn {key, raw}, acc ->
          value = PluginSettingsGroup.stored_value(PluginSettingsGroup.field(id, key), raw)
          Map.update(acc, id, %{key => value}, &Map.put(values_of(&1), key, value))
        end)
      end)
    end)
  end

  def handle_event(event, params, socket) do
    Logger.warning("ConfigurationEditor ignored #{event}: #{inspect(params)}")
    {:noreply, socket}
  end

  defp values_of(%{} = values), do: values
  defp values_of(_other), do: %{}

  defp update_plugins(socket, fun) do
    settings = socket.assigns.settings || %{}
    plugins = fun.(PluginSettingsGroup.plugins(settings))
    notify(socket, PluginSettingsGroup.put_plugins(settings, plugins))
  end

  defp notify(socket, settings) do
    if settings == socket.assigns.settings do
      {:noreply, socket}
    else
      Editor.notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  defp change(params, socket) do
    prefix = socket.assigns.prefix

    settings =
      Enum.reduce(@fields, socket.assigns.settings || %{}, fn {key, suffix}, acc ->
        case Map.fetch(params, "#{prefix}-#{suffix}") do
          {:ok, value} -> put_setting(acc, key, value)
          :error -> acc
        end
      end)

    notify(socket, settings)
  end

  defp put_setting(settings, key, value) when value in ["", nil], do: Map.delete(settings, key)

  defp put_setting(settings, key, value) when key in @integer_fields do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> Map.put(settings, key, number)
      _ -> Map.put(settings, key, value)
    end
  end

  defp put_setting(settings, key, value) when key in @list_fields do
    entries =
      value
      |> String.split(~r/\R/)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if entries == [], do: Map.delete(settings, key), else: Map.put(settings, key, entries)
  end

  defp put_setting(settings, key, value), do: Map.put(settings, key, value)

  @impl true
  def render(assigns) do
    {overrides, invalid} = Overrides.parse(assigns.settings || %{})
    {timeout_min, timeout_max} = Overrides.timeout_bounds()
    {spool_min, spool_max} = Overrides.spool_threshold_bounds()

    assigns =
      assign(assigns,
        licensed: Licensing.feature_enabled?(Overrides.feature()),
        plugins: PluginSettingsGroup.plugins(assigns.settings),
        overrides: overrides,
        invalid: invalid,
        timeout_min: timeout_min,
        timeout_max: timeout_max,
        spool_min: spool_min,
        spool_max: spool_max,
        header_suggestions: header_suggestions(assigns.name_hints || %{}),
        query_suggestions:
          HeaderSuggestions.recorded(Map.get(assigns.name_hints || %{}, :query, []))
      )

    ~H"""
    <div id={@id} data-step-editor="configuration" class="space-y-4">
      <div id={"#{@prefix}-settings"} class="group/code">
        <StepFields.section_toggle id={"#{@prefix}-settings"} editing={@editing_in}>
          Configuration
        </StepFields.section_toggle>
        <div
          id={"#{@prefix}-settings-content"}
          class="mt-2 space-y-3 group-data-[collapsed]/code:hidden"
        >
          <h4 class="text-xs font-semibold text-gray-700 dark:text-gray-200">Proxy settings</h4>
          <.callout :if={not @licensed} id={"#{@prefix}-unlicensed"} kind={:info} size={:sm}>
            Replacing the tenant's settings needs the Configuration licence. Values a stored step holds are shown and kept, but not applied; Plugin settings below work in every edition.
          </.callout>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Replace the tenant's retry policy, read timeout, upstream protocol preference, spool threshold, large-body recording, recording, pipeline call traceparent and error answer detail settings, add to its redaction, and replace a reverse site's Server-Timing, for requests matching this pipeline.
          </p>
          <p
            :if={@invalid != []}
            id={"#{@prefix}-invalid"}
            class="text-xs text-red-600 dark:text-red-400"
          >
            Stored values that cannot be read and are ignored: {Enum.map_join(
              @invalid,
              ", ",
              &Overrides.describe_invalid/1
            )}. Pick a value to replace them.
          </p>
          <fieldset
            id={"#{@prefix}-proxy-settings"}
            disabled={not @licensed}
            class="grid grid-cols-1 gap-3 disabled:opacity-60"
          >
            <div>
              <label
                for={"#{@prefix}-retry-policy"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Retry Policy
              </label>
              <select
                id={"#{@prefix}-retry-policy"}
                name={"#{@prefix}-retry-policy"}
                phx-change="change"
                phx-target={@myself}
                class="alternera-input-sm w-full"
              >
                <option value="">Use Tenant Default</option>
                <option value="disabled" selected={@overrides[:retry_policy] == :disabled}>
                  Disabled - No retry
                </option>
                <option value="safe" selected={@overrides[:retry_policy] == :safe}>
                  Safe - GET/HEAD/OPTIONS/TRACE only
                </option>
                <option value="idempotent" selected={@overrides[:retry_policy] == :idempotent}>
                  Idempotent - Safe methods plus PUT/DELETE
                </option>
                <option value="all_methods" selected={@overrides[:retry_policy] == :all_methods}>
                  All Methods - Including POST/PATCH (bodyless requests only)
                </option>
              </select>
            </div>

            <div>
              <label
                for={"#{@prefix}-timeout-ms"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Timeout (milliseconds)
              </label>
              <input
                type="number"
                id={"#{@prefix}-timeout-ms"}
                name={"#{@prefix}-timeout-ms"}
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                value={@overrides[:timeout_ms] || as_typed(@settings, "timeout_ms")}
                min={@timeout_min}
                max={@timeout_max}
                placeholder="Leave empty for tenant default"
                class="alternera-input-sm w-full"
              />
            </div>

            <div>
              <label
                for={"#{@prefix}-protocol-preference"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Protocol Preference
              </label>
              <select
                id={"#{@prefix}-protocol-preference"}
                name={"#{@prefix}-protocol-preference"}
                phx-change="change"
                phx-target={@myself}
                class="alternera-input-sm w-full"
              >
                <option value="">Use Tenant Default</option>
                <option value="http1" selected={@overrides[:protocol_preference] == :http1}>
                  HTTP/1.1
                </option>
                <option value="http2" selected={@overrides[:protocol_preference] == :http2}>
                  HTTP/2
                </option>
              </select>
            </div>

            <div>
              <label
                for={"#{@prefix}-spool-threshold-bytes"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Spool threshold (bytes)
              </label>
              <input
                type="number"
                id={"#{@prefix}-spool-threshold-bytes"}
                name={"#{@prefix}-spool-threshold-bytes"}
                phx-change="change"
                phx-debounce="300"
                phx-target={@myself}
                value={
                  @overrides[:spool_threshold_bytes] || as_typed(@settings, "spool_threshold_bytes")
                }
                min={@spool_min}
                max={@spool_max}
                step="1024"
                placeholder="Leave empty for tenant default"
                aria-describedby={"#{@prefix}-spool-threshold-bytes-help"}
                class="alternera-input-sm w-full"
              />
              <p
                id={"#{@prefix}-spool-threshold-bytes-help"}
                class="text-xs text-gray-500 dark:text-gray-300 mt-1"
              >
                Above this size, a body this pipeline holds for its body steps is written to the body storage directory instead of kept in memory. At least 65,536 (64&nbsp;KiB); empty uses the tenant's spool threshold.
              </p>
            </div>

            <div>
              <label
                for={"#{@prefix}-large-body-recording"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Large bodies
              </label>
              <select
                id={"#{@prefix}-large-body-recording"}
                name={"#{@prefix}-large-body-recording"}
                phx-change="change"
                phx-target={@myself}
                aria-describedby={"#{@prefix}-large-body-recording-help"}
                class="alternera-input-sm w-full"
              >
                <option value="">Use Tenant Default</option>
                <option
                  value="file"
                  selected={@overrides[:large_body_recording] == :spill_to_file}
                >
                  Record in full to a file
                </option>
                <option value="truncate" selected={@overrides[:large_body_recording] == :truncate}>
                  Record the first part only
                </option>
              </select>
              <p
                id={"#{@prefix}-large-body-recording-help"}
                class="text-xs text-gray-500 dark:text-gray-300 mt-1"
              >
                How the exchanges this pipeline matches record a body over the inline threshold. Empty uses the tenant's large-payload file domains. A body recorded in full can be previewed in this editor.
              </p>
            </div>

            <.boolean_field
              prefix={@prefix}
              suffix="record-exchange"
              label="Record exchange"
              value={@overrides[:record_exchange]}
              myself={@myself}
            >
              Off keeps a served exchange out of the monitor and the exchange table; it is still counted in the metrics. A failed or aborted exchange is recorded anyway.
            </.boolean_field>

            <.boolean_field
              prefix={@prefix}
              suffix="record-execution"
              label="Record execution"
              value={@overrides[:record_execution]}
              myself={@myself}
            >
              Whether this exchange's pipeline executions are recorded, in place of the compiled pipelines' option. Nothing is recorded while Record exchange is off.
            </.boolean_field>

            <.boolean_field
              prefix={@prefix}
              suffix="response-decompression"
              label="Response decompression"
              value={@overrides[:response_decompression]}
              myself={@myself}
            >
              Whether a compressed response body is recorded decompressed, in place of the tenant's setting. Never changes what is forwarded.
            </.boolean_field>

            <.boolean_field
              prefix={@prefix}
              suffix="send-server-timing"
              label="Add Server-Timing"
              default_label="Use Site Default"
              value={@overrides[:send_server_timing]}
              myself={@myself}
            >
              Whether the proxy adds its timings to the upstream's responses, in place of the reverse site's setting. Has no effect on forward-proxy traffic.
            </.boolean_field>

            <.boolean_field
              prefix={@prefix}
              suffix="pipeline-calls-send-traceparent"
              label="Pipeline call traceparent"
              value={@overrides[:pipeline_calls_send_traceparent]}
              myself={@myself}
            >
              Whether the calls Request steps make after this step carry a W3C traceparent, in place of the tenant's setting. A Request step's own Send traceparent choice still decides for that step.
            </.boolean_field>

            <.list_field
              prefix={@prefix}
              suffix="redact-headers"
              label="Redact headers"
              value={as_lines(@settings, "redact_headers")}
              suggestions={@header_suggestions}
              myself={@myself}
            >
              Header names whose values are stored as [REDACTED], added to the tenant's list. Applied even when the tenant's redaction is off.
            </.list_field>

            <.list_field
              prefix={@prefix}
              suffix="redact-query-params"
              label="Redact query parameters"
              value={as_lines(@settings, "redact_query_params")}
              suggestions={@query_suggestions}
              myself={@myself}
            >
              Query parameter names whose values are stored as [REDACTED], added to the tenant's list. Applied even when the tenant's redaction is off.
            </.list_field>

            <.list_field
              prefix={@prefix}
              suffix="redact-request-body"
              label="Redact request body"
              value={as_lines(@settings, "redact_request_body")}
              myself={@myself}
            >
              Regular expressions; every match in the request body is stored as [REDACTED], added to the tenant's body patterns. Applied even when the tenant's redaction is off.
            </.list_field>

            <.list_field
              prefix={@prefix}
              suffix="redact-response-body"
              label="Redact response body"
              value={as_lines(@settings, "redact_response_body")}
              myself={@myself}
            >
              Regular expressions; every match in the response body is stored as [REDACTED], added to the tenant's body patterns. Applied even when the tenant's redaction is off.
            </.list_field>

            <div>
              <label
                for={"#{@prefix}-error-detail"}
                class="block text-xs font-medium text-gray-700 dark:text-gray-300"
              >
                Error answer detail
              </label>
              <select
                id={"#{@prefix}-error-detail"}
                name={"#{@prefix}-error-detail"}
                phx-change="change"
                phx-target={@myself}
                aria-describedby={"#{@prefix}-error-detail-help"}
                class="alternera-input-sm w-full"
              >
                <option value="">Use Tenant Default</option>
                <option value="none" selected={@overrides[:error_detail] == :none}>
                  None - the error's code, a fixed message and the request id
                </option>
                <option value="pipeline" selected={@overrides[:error_detail] == :pipeline}>
                  Pipeline - also the pipeline, the step and the error's own message
                </option>
                <option value="full" selected={@overrides[:error_detail] == :full}>
                  Full - also the call a Request step made and the upstream's own message
                </option>
              </select>
              <p
                id={"#{@prefix}-error-detail-help"}
                class="text-xs text-gray-500 dark:text-gray-300 mt-1"
              >
                How much the error answer tells when a step that runs after this one fails and nothing handles it, in place of the tenant's Pipeline error detail. May be lower or higher than the tenant's.
              </p>
            </div>

            <div :for={
              {key, suffix, label, side} <- [
                {:request_body_index, "request-body-index", "Request body index", "request"},
                {:response_body_index, "response-body-index", "Response body index", "response"}
              ]
            }>
              <.input
                type="select"
                id={"#{@prefix}-#{suffix}"}
                name={"#{@prefix}-#{suffix}"}
                label={label}
                control_size="sm"
                class="w-full"
                value={@overrides[key] && Atom.to_string(@overrides[key])}
                prompt="Auto - built by the first step that reads a JSON path"
                options={[
                  {"Always - built before the first #{side} body step", "always"},
                  {"Off - each JSON path read scans the body again", "off"}
                ]}
                phx-change="change"
                phx-target={@myself}
                aria-describedby={"#{@prefix}-#{suffix}-help"}
              />
              <p
                id={"#{@prefix}-#{suffix}-help"}
                class="text-xs text-gray-500 dark:text-gray-300 mt-1"
              >
                When the {side} body's JSON index is built. Every later JSON path read of the exchange goes through it, so a large body is parsed once. Across matched pipelines Always wins over Off.
              </p>
            </div>
          </fieldset>

          <PluginSettingsGroup.group
            prefix={@prefix}
            plugins={@plugins}
            read_only={@read_only}
            review={@review}
            myself={@myself}
          />
          <StepDefaultsReview.modal
            :if={@review_open && Map.has_key?(@review, @review_open)}
            id={"#{@prefix}-step-defaults-review"}
            name={@review_names[@review_open] || @review_open}
            item={@review[@review_open]}
            ticked={@review_ticked}
            tests={@review_tests}
            myself={@myself}
          />
        </div>
      </div>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :suffix, :string, required: true
  attr :label, :string, required: true
  attr :default_label, :string, default: "Use Tenant Default"
  attr :value, :any, required: true, doc: "the parsed override: true, false or nil"
  attr :myself, :any, required: true
  slot :inner_block, required: true, doc: "the help line"

  # An On/Off override; the empty value leaves the key out.
  defp boolean_field(assigns) do
    ~H"""
    <div>
      <label
        for={"#{@prefix}-#{@suffix}"}
        class="block text-xs font-medium text-gray-700 dark:text-gray-300"
      >
        {@label}
      </label>
      <select
        id={"#{@prefix}-#{@suffix}"}
        name={"#{@prefix}-#{@suffix}"}
        phx-change="change"
        phx-target={@myself}
        aria-describedby={"#{@prefix}-#{@suffix}-help"}
        class="alternera-input-sm w-full"
      >
        <option value="">{@default_label}</option>
        <option value="true" selected={@value == true}>On</option>
        <option value="false" selected={@value == false}>Off</option>
      </select>
      <p id={"#{@prefix}-#{@suffix}-help"} class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        {render_slot(@inner_block)}
      </p>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :suffix, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true, doc: "the stored entries, one per line"
  attr :myself, :any, required: true
  attr :suggestions, :list, default: [], doc: "the entries a line suggests"
  slot :inner_block, required: true, doc: "the help line"

  # A list override, one entry per line; an empty textarea leaves the key out.
  defp list_field(assigns) do
    ~H"""
    <div>
      <label
        for={"#{@prefix}-#{@suffix}"}
        class="block text-xs font-medium text-gray-700 dark:text-gray-300"
      >
        {@label}
      </label>
      <.suggest_input
        type="textarea"
        id={"#{@prefix}-#{@suffix}"}
        name={"#{@prefix}-#{@suffix}"}
        value={@value}
        mode="lines"
        suggestions={@suggestions}
        phx-change="change"
        phx-debounce="300"
        phx-target={@myself}
        rows="3"
        placeholder="One per line"
        spellcheck="false"
        aria-describedby={"#{@prefix}-#{@suffix}-help"}
        class="alternera-input-sm w-full font-mono"
      />
      <p id={"#{@prefix}-#{@suffix}-help"} class="text-xs text-gray-500 dark:text-gray-300 mt-1">
        {render_slot(@inner_block)}
      </p>
    </div>
    """
  end

  # The header names a Redact headers line suggests: the source exchange's
  # request and response headers, then the catalogue's of both sides, each
  # name once whatever its case.
  defp header_suggestions(hints) do
    (HeaderSuggestions.names(:request, Map.get(hints, :request_headers, [])) ++
       HeaderSuggestions.names(:response, Map.get(hints, :response_headers, [])))
    |> Enum.uniq_by(&String.downcase(&1.value))
  end

  # A stored list as the textarea shows it, one entry per line. It is read
  # from the settings rather than the parsed overrides, so a pattern the
  # parser refused is shown as typed and can be corrected.
  defp as_lines(settings, key) when is_map(settings) do
    case Map.get(settings, key) do
      entries when is_list(entries) -> entries |> Enum.filter(&is_binary/1) |> Enum.join("\n")
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp as_lines(_settings, _key), do: ""

  # A number the parser refused is shown as typed, so it can be corrected.
  defp as_typed(settings, key) when is_map(settings) do
    case Map.get(settings, key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp as_typed(_settings, _key), do: ""
end
