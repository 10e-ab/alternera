defmodule AlterneraProxyWeb.PipelinesLive.Plugins.ResourceLookupEditor do
  @moduledoc """
  Editor for a Resource lookup step's settings
  (`AlterneraProxy.Plugins.ResourceLookup`), mounted by the pipeline editor
  once per step:

    * **Resource** (`resource`): a select of the resources this build has
      with a lookup key (`Resources.Registry`), by label and name; a stored
      name the build lacks stays listed, so a save names it.
    * **Key** (`key`): a template. A key stored as a location (YAML or the
      API) is shown read-only, as JSON; it is changed where it was written.
    * **Default** (`default`): a template written on a miss; blank is
      none, so a miss fails with `resource_not_found`. A JSON default
      (or `null`) is shown as JSON, and typing replaces it with text.
    * **To** (`targets`), the `TargetList` of
      `Plugins.ResourceLookup.outputs/0`.

  Assigns from the pipeline editor: `id`, `prefix`, `node_key`, `settings`
  (with the step's side in `direction`), `errors`, `read_only`,
  `json_paths`, `name_hints`, `steps_before` and `notify`. Fields report
  through `change` (`_target` naming the field), the To list through
  `targets`, `add_target` and `remove_target`; the settings go to the
  pipeline editor with `PipelinesLive.Editor.notify_step_settings_changed/2`.
  """
  use AlterneraProxyWeb, :live_component
  require Logger

  import AlterneraProxy.Plugin.Editor.SuggestInput, only: [suggest_input: 1]

  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxy.Plugin.Editor.TargetList
  alias AlterneraProxy.Plugin.Editor.TemplateSuggestions
  alias AlterneraProxy.Plugins.ResourceLookup
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.StepFields

  @keys ~w(resource key default direction targets)
  @input_class "alternera-input-sm w-full"
  @select_class "alternera-input-sm"

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:errors, fn -> [] end)
     |> assign_new(:read_only, fn -> false end)
     |> assign_new(:editing_in, fn -> nil end)
     |> assign_new(:json_paths, fn -> %{} end)
     |> assign_new(:name_hints, fn -> %{} end)
     |> assign_new(:steps_before, fn -> [] end)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{read_only: true}} = socket) do
    Logger.warning(
      "ResourceLookupEditor #{event} refused: the pipeline editor is read-only (#{inspect(Map.keys(params))})"
    )

    {:noreply, socket}
  end

  def handle_event("change", %{"_target" => [name]} = params, socket)
      when is_map_key(params, name) do
    settings = settings(socket.assigns.settings)
    field = String.replace_prefix(name, socket.assigns.prefix <> "-", "")
    change(socket, settings, field, Map.fetch!(params, name))
  end

  def handle_event("targets", params, socket) do
    %{prefix: prefix, settings: raw} = socket.assigns
    settings = settings(raw)

    case TargetList.changed(params, prefix, rows(settings), side(settings), outputs()) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning(
          "ResourceLookupEditor ignored a To row change: #{inspect(Map.keys(params))}"
        )

        {:noreply, socket}
    end
  end

  def handle_event("add_target", _params, socket) do
    settings = settings(socket.assigns.settings)
    put_settings(socket, put_rows(settings, TargetList.add(rows(settings), outputs())))
  end

  def handle_event("remove_target", %{"row" => row}, socket) do
    settings = settings(socket.assigns.settings)

    case TargetList.remove(rows(settings), row) do
      {:ok, rows} ->
        put_settings(socket, put_rows(settings, rows))

      :error ->
        Logger.warning("ResourceLookupEditor ignored remove_target #{inspect(row)}")
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("ResourceLookupEditor ignored #{event}: #{inspect(Map.keys(params))}")
    {:noreply, socket}
  end

  defp change(socket, settings, "resource", name) when is_binary(name),
    do: put_settings(socket, put_present(settings, "resource", String.trim(name)))

  defp change(socket, settings, "key", text) when is_binary(text),
    do: put_settings(socket, put_present(settings, "key", text))

  defp change(socket, settings, "default", text) when is_binary(text),
    do: put_settings(socket, put_present(settings, "default", text))

  defp change(socket, _settings, field, _value) do
    Logger.warning("ResourceLookupEditor ignored a change of #{field}")
    {:noreply, socket}
  end

  defp put_present(settings, key, value) do
    if String.trim(value) == "",
      do: Map.delete(settings, key),
      else: Map.put(settings, key, value)
  end

  # The pipeline editor hears of a change only when the settings changed.
  defp put_settings(socket, settings) do
    if settings == settings(socket.assigns.settings) do
      {:noreply, socket}
    else
      Editor.notify_step_settings_changed(socket.assigns, settings)
      {:noreply, assign(socket, :settings, settings)}
    end
  end

  # Only the keys the plugin reads, string keys; `targets` only with rows.
  defp settings(settings) when is_map(settings) do
    settings = Map.new(settings, fn {key, value} -> {to_string(key), value} end)

    settings
    |> Map.take(@keys)
    |> put_rows(TargetList.rows(settings, outputs()))
  end

  defp settings(_settings), do: %{}

  defp outputs, do: ResourceLookup.outputs()

  defp rows(settings), do: TargetList.rows(settings, outputs())

  defp put_rows(settings, []), do: Map.delete(settings, "targets")
  defp put_rows(settings, rows), do: Map.put(settings, "targets", rows)

  defp side(%{"direction" => "response"}), do: "response"
  defp side(%{"direction" => "answer"}), do: "answer"
  defp side(_settings), do: "request"

  defp field_text(nil), do: ""
  defp field_text(text) when is_binary(text), do: text
  defp field_text(value), do: Jason.encode!(value)

  # The resources a lookup can name, by label; a stored name the build
  # lacks stays an option, so the select shows what is stored.
  defp resource_options(current) do
    options =
      for %{lookup_key: key} = entry <- Registry.all(),
          not is_nil(key),
          do: {"#{entry.label} (#{entry.name})", entry.name}

    names = Enum.map(options, &elem(&1, 1))

    cond do
      current in [nil, ""] -> [{"Choose a resource", ""} | options]
      current in names -> options
      true -> [{"#{current} (not in this build)", current} | options]
    end
  end

  @impl true
  def render(assigns) do
    settings = settings(assigns.settings)

    assigns =
      assign(assigns,
        resource: field_text(settings["resource"]),
        resource_options: resource_options(settings["resource"]),
        key: field_text(settings["key"]),
        key_location?: is_map(settings["key"]),
        default: field_text(settings["default"]),
        rows: rows(settings),
        side: side(settings),
        outputs: outputs(),
        location_hints:
          LocationPicker.hints(assigns.name_hints || %{}, assigns.json_paths || %{}),
        template_suggestions: TemplateSuggestions.for_step(assigns),
        input_class: @input_class,
        select_class: @select_class
      )

    ~H"""
    <div id={@id} data-step-editor="resource_lookup" class="group/code">
      <StepFields.section_toggle id={@id} editing={@editing_in}>
        Configuration
      </StepFields.section_toggle>
      <div id={"#{@id}-content"} class="mt-2 space-y-3 group-data-[collapsed]/code:hidden">
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Reads one record of a resource by its lookup key and writes it as a map. A key with no record fails with resource_not_found unless a default is given.
        </p>
        <div class="grid grid-cols-1 md:grid-cols-2 gap-3">
          <div>
            <label for={"#{@prefix}-resource"} class={label_class()}>Resource</label>
            <select
              id={"#{@prefix}-resource"}
              name={"#{@prefix}-resource"}
              phx-change="change"
              phx-target={@myself}
              disabled={@read_only}
              class={["block w-full", @select_class]}
            >
              {Phoenix.HTML.Form.options_for_select(@resource_options, @resource)}
            </select>
          </div>
          <div>
            <label for={"#{@prefix}-key"} class={label_class()}>Key</label>
            <input
              :if={@key_location?}
              type="text"
              id={"#{@prefix}-key"}
              value={@key}
              disabled
              title="A key read from a location; change it where it was written (YAML or the API)"
              class={[@input_class, "font-mono"]}
            />
            <.suggest_input
              :if={!@key_location?}
              id={"#{@prefix}-key"}
              name={"#{@prefix}-key"}
              value={@key}
              mode="template"
              suggestions={@template_suggestions}
              placeholder="${var.code}"
              spellcheck="false"
              phx-change="change"
              phx-debounce="300"
              phx-target={@myself}
              disabled={@read_only}
              class={[@input_class, "font-mono"]}
            />
          </div>
        </div>
        <div>
          <label for={"#{@prefix}-default"} class={label_class()}>Default</label>
          <.suggest_input
            id={"#{@prefix}-default"}
            name={"#{@prefix}-default"}
            value={@default}
            mode="template"
            suggestions={@template_suggestions}
            placeholder="(none) a miss fails with resource_not_found"
            spellcheck="false"
            phx-change="change"
            phx-debounce="300"
            phx-target={@myself}
            disabled={@read_only}
            class={@input_class}
          />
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
        />
      </div>
    </div>
    """
  end

  defp label_class, do: "block text-xs font-medium text-gray-700 dark:text-gray-300"
end
