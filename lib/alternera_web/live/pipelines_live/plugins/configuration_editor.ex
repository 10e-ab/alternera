defmodule AlterneraWeb.PipelinesLive.Plugins.ConfigurationEditor do
  @moduledoc """
  Editor for a Configuration step's settings
  (`Alternera.Plugins.Configuration`), mounted by the pipeline editor
  once per step: the retry policy, the read timeout, the upstream
  protocol preference, the spool threshold, the large-body recording,
  whether the exchange and its pipeline executions are recorded, whether a
  response body is recorded decompressed, whether a reverse site adds its
  Server-Timing, whether pipeline calls carry a traceparent, and the header
  names, query parameter names and request and response body patterns
  redacted in what is recorded, and how much the error answer of a failed
  exchange tells. Each is optional ("Use Tenant Default", "Use
  Site Default" or an empty list leaves the key out). Values and ranges are
  `Pipelines.SettingOverrides`'.

  The Plugin settings group (`ConfigurationEditor.PluginSettingsGroup`)
  edits the step's `plugins` key.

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
  use AlterneraWeb, :live_component
  require Logger

  alias Alternera.Pipelines.SettingOverrides
  alias Alternera.Plugin.Editor.HeaderSuggestions
  alias AlterneraWeb.Components.SettingOverridesFields
  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.Editor.StepFields
  alias AlterneraWeb.PipelinesLive.Plugins.ConfigurationEditor.PluginSettingsGroup
  alias AlterneraWeb.PipelinesLive.Plugins.ConfigurationEditor.StepDefaultsReview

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
  # form sent; a field not among them keeps its value.
  def handle_event("change", params, socket), do: change(params, socket)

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
    socket.assigns.settings
    |> SettingOverridesFields.settings_from_params(params, socket.assigns.prefix)
    |> then(&notify(socket, &1))
  end

  @impl true
  def render(assigns) do
    {_overrides, invalid} = SettingOverrides.parse(assigns.settings || %{})

    assigns =
      assign(assigns,
        plugins: PluginSettingsGroup.plugins(assigns.settings),
        invalid: invalid,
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
              &SettingOverrides.describe_invalid/1
            )}. Pick a value to replace them.
          </p>
          <SettingOverridesFields.fieldset
            prefix={@prefix}
            settings={@settings}
            target={@myself}
            header_suggestions={@header_suggestions}
            query_suggestions={@query_suggestions}
          />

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

  # The header names a Redact headers line suggests: the source exchange's
  # request and response headers, then the catalogue's of both sides, each
  # name once whatever its case.
  defp header_suggestions(hints) do
    (HeaderSuggestions.names(:request, Map.get(hints, :request_headers, [])) ++
       HeaderSuggestions.names(:response, Map.get(hints, :response_headers, [])))
    |> Enum.uniq_by(&String.downcase(&1.value))
  end
end
